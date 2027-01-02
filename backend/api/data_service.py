"""Data service.

Public API functions (search_player, get_current_stats, get_career_stats,
get_current_pitching_stats, get_career_pitching_stats) read ONLY from
PostgreSQL.

Nothing here fetches from Baseball-Reference: WAR and the WAR-derived columns
are stored values, kept as they are and never refreshed
(tests/test_no_baseball_reference.py).
"""

import csv
import datetime
import json
import logging
import math
import os
import sys
import threading
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from typing import Optional
from zoneinfo import ZoneInfo

# MLB schedules games off Eastern time — a 10pm-PT start that
# crosses midnight UTC still belongs to the ET calendar day it
# started on. Gamelog rows and game-context dates are normalized
# through this zone before storage / display so a Dodgers night
# game doesn't get filed under the next day.
_MLB_LOCAL_TZ = ZoneInfo("America/New_York")

import pandas as pd
from dotenv import load_dotenv

log = logging.getLogger(__name__)

load_dotenv(os.path.join(os.path.dirname(__file__), "..", ".env"))

# Allow `from database import ...` whether running from /app/api (Docker)
# or backend/api (local venv).
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from sqlalchemy import BigInteger, and_, case, cast, func, or_, text as _sa_text
from sqlalchemy.orm import aliased

from database import connection, crud
from database.models import PitcherSeason as _PitcherSeason
from database.models import PlayerSeason as _PlayerSeason
from database.models import Player as _PlayerModel
from database.models import Pitcher as _PitcherModel

_PS_COLUMNS       = [c.key for c in _PlayerSeason.__table__.columns  if c.key != "player_id"]
_PS_PITCH_COLUMNS = [c.key for c in _PitcherSeason.__table__.columns if c.key != "player_id"]

# Leagues whose seasons carry no OPS+ / ERA+ (no game scores for a park
# factor), so a career total skips them instead of turning unknown.
from postseason_stats import NEGRO_CIRCUITS as _NO_PLUS_LEAGUES
import own_ids
import roster_positions
import war_source
from database.models import WarSeason as _WarSeason

# Bio fields exposed by search results and batting/pitching stats responses.
_BIO_COLUMNS = [
    "position", "bats", "throws", "height", "weight",
    "birth_year", "birth_month", "birth_day",
    "death_year", "death_month", "death_day",
    "birth_city", "birth_state", "birth_country",
    "debut", "final_game",
    "heat_score", "heat_tier", "heat_updated",
]

# Player headshots were removed 2026-08-15. The API no longer emits a
# `headshot_url` on any response, and the URL builder that pointed at MLB's
# photo CDN is gone with it. Note the old template also carried MLB's generic
# silhouette as a Cloudinary default, so a player with no portrait still
# resolved to an MLB asset — removing the builder removes that too. iOS
# tolerates the absent key: the field is an optional on every model that
# decoded it, and each render site falls back to a placeholder.


def _hof_summary(db, player_id: int) -> tuple[bool, Optional[int]]:
    """Look up (is_hof, hof_year). is_hof = any inducted=True row, hof_year =
    that row's year. Returns (False, None) when the player has no HOF entry."""
    rows = crud.get_player_hof(db, player_id)
    inducted = next((h for h in rows if h.inducted), None)
    return (inducted is not None, inducted.year_inducted if inducted else None)


def _shown_position(row) -> Optional[str]:
    """The position a response carries: an active hitter's from his team's roster
    (`roster_positions`), else the stored one."""
    if isinstance(row, _PlayerModel):
        return roster_positions.current(row.bdl_id, row.position)
    return getattr(row, "position", None)


def _bio_dict(row, db=None) -> dict:
    """Pull bio fields off a Player/Pitcher ORM row, plus (when a session is
    provided) HOF status. The session is required for is_hof / hof_year —
    without it those fields are False / None.

    Callers always have a session in scope (search_player and the four
    get_*_stats functions all build the dict inside the with-block), so HOF
    fields are always populated in practice.
    """
    if row is None:
        return {}
    out = {k: getattr(row, k, None) for k in _BIO_COLUMNS}
    out["position"] = _shown_position(row)
    y, m, d = out.get("birth_year"), out.get("birth_month"), out.get("birth_day")
    out["birthdate"] = (
        f"{int(y):04d}-{int(m):02d}-{int(d):02d}" if (y and m and d) else None
    )
    # Mirror the birthdate derivation for death. Guarded on death_year so
    # living players (no death data) get deathdate=None. Month/day can be
    # missing for some historical rows even when the year is known, so fall
    # back to a year-only ISO date in that case rather than dropping it.
    dy, dm, dd = out.get("death_year"), out.get("death_month"), out.get("death_day")
    if dy:
        out["deathdate"] = (
            f"{int(dy):04d}-{int(dm):02d}-{int(dd):02d}" if (dm and dd)
            else f"{int(dy):04d}"
        )
    else:
        out["deathdate"] = None
    # `bdl_id` is the FK iOS uses to filter BDL `/stats?game_ids[]=`
    # responses to a single player. The column is stamped per-side
    # (so `_BIO_COLUMNS` skips it — those are bio fields shared
    # across players/pitchers); read it directly off the row here.
    out["bdl_id"] = getattr(row, "bdl_id", None)
    if db is not None:
        is_hof, hof_year = _hof_summary(db, row.player_id)
        out["is_hof"]   = is_hof
        out["hof_year"] = hof_year
    else:
        out["is_hof"]   = False
        out["hof_year"] = None
    return out

# Historical seasons never change; current season updates throughout the day.
_TTL_HISTORICAL = int(os.getenv("CACHE_TTL_HISTORICAL", str(24 * 3600)))  # 24 h
_TTL_CURRENT    = int(os.getenv("CACHE_TTL_CURRENT",    str(30 * 60)))    # 30 min

# Baseball Reference franchise codes (as stored on older rows) -> full display
# names.
_TEAM_DISPLAY: dict[str, str] = {
    "ARI": "Arizona",       "ATL": "Atlanta",        "BAL": "Baltimore",
    "BOS": "Boston",        "CHC": "Chicago",        "CHW": "Chicago",
    "CIN": "Cincinnati",    "CLE": "Cleveland",      "COL": "Colorado",
    "DET": "Detroit",       "HOU": "Houston",        "KCR": "Kansas City",
    "LAA": "Los Angeles",   "LAD": "Los Angeles",    "MIA": "Miami",
    "MIL": "Milwaukee",     "MIN": "Minnesota",      "NYM": "New York",
    "NYY": "New York",      "OAK": "Oakland",        "PHI": "Philadelphia",
    "PIT": "Pittsburgh",    "SDP": "San Diego",      "SEA": "Seattle",
    "SFG": "San Francisco", "STL": "St. Louis",      "TBR": "Tampa Bay",
    "TEX": "Texas",         "TOR": "Toronto",        "WSN": "Washington",
}

# Chadwick bbref ↔ mlbam bridge — shipped in `backend/data/lahman/`. Used
# by the targeted backfill to fill `bbref_id` on players whose Lahman
# load skipped them (mostly fresh debuts whose Chadwick row landed
# before they made the People.csv).
_CHADWICK_CSV = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "data", "lahman", "chadwick_mlb.csv",
)

# Chadwick key_retro ↔ key_mlbam bridge — slimmed (3 cols, rows with a
# non-empty key_retro) from the full 16-shard register. Shipped in
# `backend/data/retrosheet/`. Used to stamp `retro_id` on player/pitcher
# bio rows for the Retrosheet historical ingest.
_CHADWICK_RETRO_CSV = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "data", "retrosheet", "chadwick_retro_bridge.csv",
)

# ---------------------------------------------------------------------------
# Simple in-memory TTL cache (used only by the fetch_and_save_* helpers).
# ---------------------------------------------------------------------------

# ⚠️ THIS IS NOT THE SAME CACHE AS `main.py`'s `_cache`, AND THE DIFFERENCE
# MATTERS. There are two: `cache.TTLCache`, which `main.py` uses for whole
# endpoint payloads and which the nightly CLEARS at the end of every run so iOS
# sees new numbers immediately; and this one, a plain dict behind `_cached()`,
# which holds upstream fetch results inside this module. The nightly's
# `cache.clear()` does NOT touch this store.
#
# That asymmetry is currently correct, by accident rather than design, and this
# comment exists so the next person does not have to rediscover it. The
# `form_baseline:*` entry here is a count of games played BEFORE the recent
# window, plus each team's last ten results there — it changes only when the
# window boundary moves, i.e. once a day —
# so the nightly clearing it would throw away a 30-request fetch to rebuild an
# identical number. The payload cache SHOULD be cleared by the nightly, because
# the standings rows underneath it really did just change.
#
# If a future change needs this store cleared too, clear it deliberately and
# say why — do not widen `cache.clear()` to cover both on the assumption they
# are the same thing.
_store: dict = {}

# Cached Chadwick mlbam → bbref reverse map; populated on first access
# and reused for the life of the process.
_chadwick_mlbam_to_bbref: Optional[dict[int, str]] = None

# Cached Chadwick mlbam → retro map; same lifecycle as the bbref map.
_chadwick_mlbam_to_retro: Optional[dict[int, str]] = None


def _load_chadwick_mlbam_to_bbref() -> dict[int, str]:
    """Return the {key_mlbam: key_bbref} reverse map. Cached after the
    first load — the CSV is ~1 MB and only read once per process.
    Returns an empty dict (and logs once) if the CSV is missing, so
    callers can degrade gracefully."""
    global _chadwick_mlbam_to_bbref
    if _chadwick_mlbam_to_bbref is not None:
        return _chadwick_mlbam_to_bbref
    bridge: dict[int, str] = {}
    try:
        with open(_CHADWICK_CSV, newline="", encoding="utf-8-sig") as fh:
            for row in csv.DictReader(fh):
                bbref = row.get("key_bbref")
                mlbam = row.get("key_mlbam")
                if bbref and mlbam:
                    try:
                        bridge[int(mlbam)] = bbref
                    except (TypeError, ValueError):
                        continue
    except FileNotFoundError:
        log.warning("Chadwick bridge CSV not found at %s — bbref_id "
                    "lookups will return None", _CHADWICK_CSV)
    bridge.update({p["player_id"]: p["bbrefID"] for p in own_ids.players()})
    _chadwick_mlbam_to_bbref = bridge
    return bridge


def _load_chadwick_mlbam_to_retro() -> dict[int, str]:
    """Return the {key_mlbam: key_retro} map from the slimmed Chadwick retro
    bridge. Cached after the first load — the CSV is ~0.63 MB and only read
    once per process. Returns an empty dict (and logs once) if the CSV is
    missing, so callers can degrade gracefully."""
    global _chadwick_mlbam_to_retro
    if _chadwick_mlbam_to_retro is not None:
        return _chadwick_mlbam_to_retro
    bridge: dict[int, str] = {}
    try:
        with open(_CHADWICK_RETRO_CSV, newline="", encoding="utf-8-sig") as fh:
            for row in csv.DictReader(fh):
                retro = row.get("key_retro")
                mlbam = row.get("key_mlbam")
                if retro and mlbam:
                    try:
                        bridge[int(mlbam)] = retro
                    except (TypeError, ValueError):
                        continue
    except FileNotFoundError:
        log.warning("Chadwick retro bridge CSV not found at %s — retro_id "
                    "population will be a no-op", _CHADWICK_RETRO_CSV)
    bridge.update({p["player_id"]: p["retroID"] for p in own_ids.players()})
    _chadwick_mlbam_to_retro = bridge
    return bridge


# Per-key locks for the single-flight guard in `_cached`. `_inflight_registry`
# guards the dict itself and is held only long enough to look a lock up — never
# across a fetch — so a miss on one key cannot block a hit on another.
#
# The dict grows one entry per distinct cache key and is never pruned. A
# `threading.Lock` is tens of bytes and the key space here is bounded by real
# usage (players, seasons, one form baseline a day), so this is deliberate
# rather than overlooked; if the key space ever becomes unbounded, evict here.
_inflight_registry = threading.Lock()
_inflight: dict[str, threading.Lock] = {}


def _key_lock(key: str) -> threading.Lock:
    with _inflight_registry:
        lock = _inflight.get(key)
        if lock is None:
            lock = _inflight[key] = threading.Lock()
        return lock


def _cached(
    key: str,
    fn,
    ttl: int = _TTL_CURRENT,
    fall_back_to_stale_on_error: bool = False,
):
    """TTL cache with an optional "serve stale on failure" mode.

    Default behavior unchanged: return cached value when fresh,
    re-fetch via `fn()` otherwise.

    `fall_back_to_stale_on_error=True` adds one extra branch: if
    `fn()` raises, and a previous (now-expired) cached value still
    exists in `_store`, return that previous value rather than
    propagating the exception.
    """
    entry = _store.get(key)
    if entry and (time.monotonic() - entry["ts"]) < ttl:
        return entry["value"]

    # ⚠️ SINGLE-FLIGHT. Without this, N simultaneous misses on one key each run
    # `fn()`. For the form baseline that is N × 30 sequential BDL pages, fired
    # at exactly the moment the upstream may already be the reason for the
    # miss — the failure mode multiplies the load precisely when it is least
    # affordable.
    lock = _key_lock(key)

    # ⚠️ STALE BEATS BLOCKED, WHEN THERE IS SOMETHING STALE TO SERVE. If a
    # rebuild is already in flight and we hold a previous value, return it
    # rather than queue behind a walk that can take 17 seconds. The value is
    # expired, not wrong — one TTL out of date is a far better answer than a
    # request that outlives the client's 30-second timeout.
    #
    # `locked()` is a racy snapshot and that is acceptable here: the two ways
    # it can be wrong are serving a stale value the holder had just replaced,
    # and blocking where we could have served stale. Both are benign.
    if entry is not None and lock.locked():
        return entry["value"]

    # No previous value — the boot case — so blocking is right: there is
    # nothing to serve, and the alternative is every waiter starting its own
    # walk. One thread fetches; the rest wait and take its result.
    with lock:
        # ⚠️ THE WAITER TAKES THE HOLDER'S RESULT RATHER THAN RE-FETCHING. This
        # re-read is what makes the lock single-flight instead of merely
        # serialising two identical walks back to back, which would be no
        # better than no lock at all.
        entry = _store.get(key)
        if entry and (time.monotonic() - entry["ts"]) < ttl:
            return entry["value"]
        try:
            result = fn()
        except Exception as exc:
            if fall_back_to_stale_on_error and entry is not None:
                age_s = time.monotonic() - entry["ts"]
                log.warning(
                    "fetch failed for cache key %r — returning previous cached value "
                    "(age %.0fs): %s", key, age_s, exc,
                )
                return entry["value"]
            raise
        _store[key] = {"value": result, "ts": time.monotonic()}
        return result


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _current_year() -> int:
    """The CALENDAR year. For the nightly and admin jobs only — they must start
    writing the new season on Jan 1. Anything a user sees asks `display_season()`."""
    return datetime.date.today().year


_DISPLAY_SEASON = {"year": None, "at": 0.0}
_DISPLAY_SEASON_TTL_S = 600


def display_season() -> int:
    """The season users see as "this season": the latest year in which games were
    PLAYED (a season row with G > 0). In December that is the season just finished,
    and it stays so through Jan 1 until the new season's first games are written —
    the calendar year would make every player "retired" and every current-season
    screen empty for three months, and max(year) alone would too, because the
    roster sync creates the new season's placeholder rows (no games) on Jan 1.
    Cached 10 minutes; falls back to the calendar year if the database can't say."""
    now = time.time()
    if _DISPLAY_SEASON["year"] is not None and now - _DISPLAY_SEASON["at"] < _DISPLAY_SEASON_TTL_S:
        return _DISPLAY_SEASON["year"]
    year = None
    if connection.db_available():
        try:
            with connection.get_session() as db:
                year = db.execute(_sa_text(
                    'SELECT greatest((SELECT max(year) FROM player_seasons WHERE "G" > 0), '
                    '(SELECT max(year) FROM pitcher_seasons WHERE "G" > 0))')).scalar()
        except Exception:  # noqa: BLE001 — never let the probe break a request
            year = None
    year = int(year) if year else _current_year()
    _DISPLAY_SEASON.update(year=year, at=now)
    return year


def _ip_to_decimal(ip) -> float:
    """Convert baseball IP notation (e.g. 30.1 = 30⅓ innings) to decimal."""
    if pd.isna(ip):
        return 0.0
    ip = float(ip)
    whole = int(ip)
    outs = round((ip - whole) * 10)   # .1 → 1 out, .2 → 2 outs
    return whole + outs / 3


def _fip(hr: float, bb: float, hbp: float, so: float, ip_dec: float) -> Optional[float]:
    """FIP = (13*HR + 3*(BB+HBP) - 2*SO) / IP + ~3.10 constant."""
    if not ip_dec:
        return None
    return round(((13 * hr + 3 * (bb + hbp) - 2 * so) / ip_dec) + 3.10, 2)


def _safe(val):
    """Convert numpy/pandas scalars to JSON-safe Python types."""
    if pd.isna(val):
        return None
    if isinstance(val, float):
        return round(float(val), 3)
    if hasattr(val, "item"):          # numpy scalar
        return val.item()
    return val


def _safe_col(row, col: str):
    """row[col] via _safe(), but None if col is missing from the Series.

    Used when reading fields that may not exist in older / partial source
    rows (e.g. SH / SF / GIDP / SHO depending on year).
    """
    if col not in row.index:
        return None
    return _safe(row[col])


def _batting_derived(r) -> dict:
    """Compute derived batting stats from a batting_stats_bref row."""
    def _f(col):
        v = r[col]
        return float(v) if pd.notna(v) else 0.0

    pa  = _f("PA");  ab  = _f("AB");  h   = _f("H")
    hr  = _f("HR");  bb  = _f("BB");  ibb = _f("IBB")
    hbp = _f("HBP"); so  = _f("SO");  sf  = _f("SF")
    doubles = _f("2B"); triples = _f("3B")
    ba  = _f("BA");  slg = _f("SLG")

    babip_denom = ab - so - hr + sf
    babip = round((h - hr) / babip_denom, 3) if babip_denom > 0 else None

    iso = round(slg - ba, 3) if slg and ba else None

    bb_pct = round(bb / pa, 3) if pa > 0 else None
    k_pct  = round(so / pa, 3) if pa > 0 else None

    singles = h - doubles - triples - hr
    woba_num = (0.69 * (bb - ibb) + 0.72 * hbp + 0.89 * singles
                + 1.27 * doubles + 1.62 * triples + 2.10 * hr)
    woba_den = ab + (bb - ibb) + sf + hbp
    woba = round(woba_num / woba_den, 3) if woba_den > 0 else None

    return {
        "BABIP": babip,
        "ISO":   iso,
        "BB_pct": bb_pct,
        "K_pct":  k_pct,
        "wOBA":  woba,
    }


def _db_row_to_season(row) -> dict:
    """Convert a PlayerSeason ORM row to a season dict."""
    return {k: getattr(row, k) for k in _PS_COLUMNS}


def _db_pitcher_row_to_season(row) -> dict:
    """Convert a PitcherSeason ORM row to a season dict."""
    return {k: getattr(row, k) for k in _PS_PITCH_COLUMNS}


# ---------------------------------------------------------------------------
# Public API — DB-only reads
# ---------------------------------------------------------------------------

# Reverse maps for resolving the messy `team` column to a stable Lahman-style
# code. The DB stores three different shapes depending on which loader wrote
# the row:
#   • Lahman → raw teamID, e.g. "NYA", "BOS", "SLN"
#   • the former nightly bref override → bref Tm, e.g. "NYY", "STL"
#   • the former nightly bwar merge → city via _TEAM_DISPLAY, e.g. "New York"
# The first two are already 2–3 char uppercase codes and pass through. The
# third needs a reverse lookup, sometimes with the league to disambiguate
# two-team cities (NYY vs NYM, LAN vs LAA, CHA vs CHN).
_CITY_TO_CODE: dict[str, str] = {
    "Arizona":       "ARI",
    "Atlanta":       "ATL",
    "Baltimore":     "BAL",
    "Boston":        "BOS",
    "Cincinnati":    "CIN",
    "Cleveland":     "CLE",
    "Colorado":      "COL",
    "Detroit":       "DET",
    "Houston":       "HOU",
    "Kansas City":   "KCA",
    "Miami":         "MIA",
    "Milwaukee":     "MIL",
    "Minnesota":     "MIN",
    "Oakland":       "OAK",
    # 2025 rebrand — the former bref / bwar loaders wrote the bare team name with no
    # city prefix once the team relocated. Same franchise as OAK so the
    # downstream lookups stay consistent.
    "Athletics":     "OAK",
    "Philadelphia":  "PHI",
    "Pittsburgh":    "PIT",
    "San Diego":     "SDN",
    "San Francisco": "SFN",
    "Seattle":       "SEA",
    "St. Louis":     "SLN",
    "Tampa Bay":     "TBA",
    "Texas":         "TEX",
    "Toronto":       "TOR",
    "Washington":    "WAS",
}

_CITY_LEAGUE_TO_CODE: dict[tuple[str, str], str] = {
    ("Chicago",     "AL"): "CHA",
    ("Chicago",     "NL"): "CHN",
    ("Los Angeles", "AL"): "LAA",
    ("Los Angeles", "NL"): "LAN",
    ("New York",    "AL"): "NYA",
    ("New York",    "NL"): "NYN",
}


def _resolve_team_code(team: Optional[str], league: Optional[str]) -> Optional[str]:
    """Normalize a team-column value to a Lahman-style code.

    Returns None when input is empty. Returns the value unchanged when it
    already looks like a code (uppercase letters/digits, ≤4 chars). For
    city display values, falls back to (city, league) → code, then plain
    city → code. Returns None if none of those resolve."""
    if not team:
        return None

    short = len(team) <= 4 and team.replace(".", "").isalnum() and team.upper() == team
    if short:
        return team

    if league:
        code = _CITY_LEAGUE_TO_CODE.get((team, league))
        if code:
            return code

    return _CITY_TO_CODE.get(team)


def _latest_team_info(
    db, player_id: int, *, pitcher: bool,
) -> tuple[Optional[str], Optional[str], Optional[int]]:
    """(team_display, team_code, latest_season) from the player's most
    recent season row across BOTH `pitcher_seasons` AND `player_seasons`.

    ⚠️ `latest_season` IS THE HONEST ANSWER TO "IS HE STILL PLAYING". It is
    the year of a row we actually hold, so it cannot go stale the way
    `mlb_last_season` does: that column is only cleared when a player turns
    up on BDL's ACTIVE roster, and BDL leaves men off it for a spell after an
    injury or a demotion. Emmet Sheehan had twenty-one appearances in 2026
    and `mlb_last_season` still read 2025, so the app opened his profile on
    the Career tab with no Overview — it believed he had retired.

    Looking at only one side leaves stale-data holes for ex-NL
    pitchers (Tyler Rogers et al.): they have batting rows in
    `player_seasons` from their pre-2022 NL plate appearances but
    their current team only lives on the pitcher side. When
    `search_player` runs its pitchers-then-players merge, the
    second pass overwrites the (correct) pitcher result with the
    (stale) batting one. Unifying the lookup picks the truly
    latest row regardless of which side it lives on.

    The `pitcher` parameter is kept for backward compatibility but
    no longer affects the result — both season tables are read
    every time. Two-way players (Ohtani: same team both sides)
    aren't affected; the answer matches either way.

    Returns (None, None, None) when the player has no season rows in
    either table."""
    _ = pitcher
    rows = (
        crud.get_pitcher_seasons(db, player_id)
        + crud.get_player_seasons(db, player_id)
    )
    if not rows:
        return None, None, None
    latest = max(rows, key=lambda r: r.year or 0)
    # The row may be the new season's roster placeholder (team only, from Jan 1):
    # right for his club, but not a season he has played — so never past the
    # season shown as current. A man who missed that season still reads active.
    latest_year = min(latest.year, display_season()) if latest.year else latest.year
    team = latest.team
    # bref / bwar can emit multi-stint aggregate rows for traded
    # players ("Minnesota,New York" or "MIN,NYY") where the team
    # column lists every stint joined by commas in chronological
    # order. The last piece is the player's most recent club —
    # take it so display + code resolution stay sensible instead
    # of bailing to NULL on the multi-team string.
    if team and "," in team:
        team = team.split(",")[-1].strip()
    return team, _resolve_team_code(team, latest.league), latest_year


# Codes that are one franchise under another name or city, so a man's games with it add up.
_FRANCHISE = {
    "BSN": "ATL", "MLN": "ATL", "ML1": "ATL", "NY1": "SFN", "BRO": "LAN", "WS1": "MIN", "WS2": "TEX",
    "SLA": "BAL", "PHA": "OAK", "KC1": "OAK", "ATH": "OAK", "MON": "WAS", "CAL": "LAA", "ANA": "LAA",
    "FLO": "MIA", "SE1": "MIL", "ML4": "MIL",
}


def _main_clubs(db, player_ids, *, league: Optional[str] = None) -> dict[int, str]:
    """{player_id: club code} of the club each player played the most games for (Isaac, 2026-12-29: what a RETIRED
    player is labelled with; his last club put Babe Ruth on the Boston Braves and Willie Mays on the Mets).

    A franchise that moved counts as one club (New York and San Francisco Giants), shown under the code he played
    most of those games for. A traded season is split by its per-club rows where we hold them, else it counts for the
    club on the season row. A season's games are the larger of the batting and pitching rows' (each may count only its
    own side). Ties go to the club he played for last. With `league`, only that league's seasons count."""
    ids = sorted({int(p) for p in player_ids})
    if not ids:
        return {}
    import club_boards
    from database.models import PitcherSeasonStint as _PitStint, PlayerSeasonStint as _BatStint
    games: dict[tuple, int] = {}                    # (player, year, club) -> games
    for season, stint in ((_PlayerSeason, _BatStint), (_PitcherSeason, _PitStint)):
        rows = db.query(season.player_id, season.year, season.team, season.league, season.G).filter(
            season.player_id.in_(ids)).all()
        split: dict[tuple, list] = {}
        for pid, year, team, g in db.query(stint.player_id, stint.year, stint.team, stint.G).filter(
                stint.player_id.in_(ids)).all():
            split.setdefault((pid, year), []).append((team, g))
        for pid, year, team, lg, g in rows:         # season rows decide which years count (hidden leagues are filtered there)
            clubs = split.get((pid, year)) or []
            if len(clubs) < 2:
                clubs = [(_resolve_team_code(team, lg), g)]
            for code, n in clubs:
                if not code:
                    continue
                if league and (lg if len(clubs) == 1 else
                               club_boards.club_league(club_boards._leagues(db), year, code)) != league:
                    continue
                key = (pid, year, code)
                games[key] = max(games.get(key, 0), n or 0)
    by_franchise: dict[int, dict] = {}
    for (pid, year, code), n in games.items():
        f = by_franchise.setdefault(pid, {}).setdefault(_FRANCHISE.get(code, code), {"g": 0, "last": 0, "codes": {}})
        f["g"] += n
        f["last"] = max(f["last"], year)
        c = f["codes"].setdefault(code, [0, 0])
        c[0] += n
        c[1] = max(c[1], year)
    out = {}
    for pid, clubs in by_franchise.items():
        best = max(clubs.values(), key=lambda f: (f["g"], f["last"]))
        out[pid] = max(best["codes"].items(), key=lambda kv: tuple(kv[1]))[0]
    return out


def _shown_club(db, player_id: int, team: Optional[str], code: Optional[str], latest_season: Optional[int]) -> tuple:
    """(current_team, team_code) to show for one player: his club, or his main club once retired."""
    if latest_season is None or latest_season >= display_season():
        return team, code
    main = _main_clubs(db, [player_id]).get(player_id)
    return (main, main) if main else (team, code)


# Position values that mark a batter row as a "phantom" — i.e. the player
# isn't really a hitter, the row just exists because a pure pitcher took a
# plate appearance. A genuine hitter/two-way player carries a real fielding
# position (OF, DH, 1B, ...) instead. The PITCHER row's position is ALWAYS
# "P", so it can't discriminate — only the batter row's position can.
_PITCHER_POSITION_CODES = {"P", "SP", "RP", "CL", "CP", "RHP", "LHP"}

# Volume gate for the phantom check: a batter row is treated as a pitcher's
# stray row when career pitching volume dominates — at least this many career
# IP, with fewer career PA than IP. Position players have ~0 IP; genuine
# two-way players (Ohtani: ~4600 PA vs ~600 IP) carry far more PA than IP, so
# only pure pitchers with stray batting data trip this.
_PHANTOM_MIN_CAREER_IP = 50

# A blank-position batter row is a hitter's only with at least this many PA
# (and PA >= 3 x IP) — see `_batter_row_is_phantom`.
_BLANK_ROW_MIN_PA = 50


def _batter_row_is_phantom(batter_row, pitcher_row, db) -> bool:
    """True when a player's batter row reflects a pitcher rather than a real
    hitter. Three signals:

      1. A pitcher position on the batter row (Misiorowski = "P").
      2. A BLANK position — but only when the volumes agree. A blank alone
         used to be enough, so a hitter who pitched once opened as a pitcher
         with no batting side (Paul O'Neill: 8,329 PA, 2.0 IP; Lefty O'Doul;
         D'Angelo Jimenez). Now a blank row is a hitter's when he batted at
         least three times as often as he pitched innings AND at least 50
         times (PA >= 3 x IP and PA >= 50); otherwise it stays a pitcher's.
         The floor keeps one-game pitchers (Rusty Yarnall: 1 PA, 1.0 IP) where
         they are.
      3. Career volume, whatever the string: pitching overwhelmingly dominates
         despite a stray fielding label. Pre-DH NL pitchers (Freeland,
         Scherzer) carry an "OF"/position string from a pinch appearance, but
         their career IP (1300+, 2900+) dwarfs their PA (198, 529). Ohtani
         (~4600 PA vs ~600 IP) stays a hitter.

    A "P" row is deliberately NOT volume-checked: the ones with big PA are
    conflated or misfiled records (Josh D. Smith 605479 pitched 16 games and
    batted 0 times per Baseball-Reference, but carries another man's 108 PA),
    and flipping them would put someone else's hitting on the page.

    The volume query runs only when the position string doesn't settle it and
    a pitcher row exists, so it costs nothing for ordinary players."""
    pos = (getattr(batter_row, "position", None) or "").strip().upper()
    if pos in _PITCHER_POSITION_CODES:
        return True
    if pitcher_row is None:
        return pos == ""

    career_ip = sum(
        (getattr(s, "IP", None) or 0.0)
        for s in crud.get_pitcher_seasons(db, pitcher_row.player_id)
    )
    career_pa = sum(
        (getattr(s, "PA", None) or 0)
        for s in crud.get_player_seasons(db, batter_row.player_id)
    )
    if pos == "":
        return not (career_pa >= 3 * career_ip and career_pa >= _BLANK_ROW_MIN_PA)
    return career_ip >= _PHANTOM_MIN_CAREER_IP and career_pa < career_ip


def _choose_active_bio_row(batter_row, pitcher_row, db):
    """When a player_id sits in BOTH the players (batter) and pitchers
    tables, pick which bio row to surface. Returns `(row, is_pitcher)`;
    assumes at least one of the two rows is non-None.

    Priority:
      1. If exactly one side is ACTIVE (`mlb_last_season IS NULL`), return
         it — fixes pitchers whose stale, retired batter row would otherwise
         shadow their active pitcher row (Eury Pérez: batter 2023, pitcher
         active).
      2. If both sides are active OR both retired, disambiguate by the
         BATTER row's position: a phantom batter row (position "P"/blank)
         belongs to a pure pitcher → return the pitcher row (Misiorowski).
      3. Otherwise keep the batter-first default — genuine position players
         and two-way players who carry a real fielding position on the
         batter row (Ohtani = "OF") stay on the batting side."""
    def _active(r):
        return r is not None and r.mlb_last_season is None

    # Only one row exists — no conflict to resolve.
    if batter_row is None:
        return pitcher_row, True
    if pitcher_row is None:
        return batter_row, False

    # Both rows exist. Prefer the active side when exactly one is active.
    if _active(pitcher_row) and not _active(batter_row):
        return pitcher_row, True
    if _active(batter_row) and not _active(pitcher_row):
        return batter_row, False

    # Both active or both retired — tell a pure pitcher (phantom batter row)
    # from a genuine hitter/two-way player, by position string and, when that
    # is inconclusive, career batting-vs-pitching volume.
    if _batter_row_is_phantom(batter_row, pitcher_row, db):
        return pitcher_row, True
    return batter_row, False


def search_player(name: str) -> list[dict]:
    """Look up players by name in the database (both batters and pitchers).

    Returns merged results from the players and pitchers tables. For a
    player who appears in BOTH (two-way players, or a pitcher who also has
    a stale batter row), `_choose_active_bio_row` prefers the active side
    so navigation never lands on a retired shadow row.
    """
    if not connection.db_available():
        return []

    # A database error is NOT "no players": it used to be swallowed into [] and read as a 404
    # "No players found". It now propagates (the endpoint answers 503).
    with connection.get_session() as db:
        import war_source
        rank_by = dict(war_version=war_source.active_version(), active_season=display_season())
        ranked_bat = crud.search_bio_ranked(db, _PlayerModel, name, **rank_by)
        ranked_pit = crud.search_bio_ranked(db, _PitcherModel, name, **rank_by)
        batter_rows  = {r.player_id: r for r, _ in ranked_bat}
        pitcher_rows = {r.player_id: r for r, _ in ranked_pit}
        # Best rank either side has for a player, then the best SEARCH_LIMIT players in that
        # order — only those get the per-player lookups below.
        key: dict[int, tuple] = {}
        for r, k in ranked_bat + ranked_pit:
            key[r.player_id] = min(k, key.get(r.player_id, k))
        order = sorted(key, key=lambda pid: key[pid])[:crud.SEARCH_LIMIT]
        out: dict[int, dict] = {}
        for pid in order:
            row, is_pitcher = _choose_active_bio_row(
                batter_rows.get(pid), pitcher_rows.get(pid), db,
            )
            team_display, team_code, latest_season = _latest_team_info(
                db, row.player_id, pitcher=is_pitcher,
            )
            out[pid] = {
                "player_id":       row.player_id,
                "name":            row.name,
                "bbref_id":        row.bbref_id,
                "retro_id":        row.retro_id,
                "mlb_debut":       row.mlb_debut,
                "mlb_last_season": row.mlb_last_season,
                "current_team":    team_display,
                "team_code":       team_code,
                # Year of the most recent season row we hold. See
                # `_latest_team_info` — this is what tells a client
                # whether a man is still playing, where
                # `mlb_last_season` can lag a year behind.
                "latest_season":   latest_season,
                "is_pitcher":      is_pitcher,
                **_bio_dict(row, db),
            }
        # A retired player is shown with his main club, not his last.
        retired = [pid for pid in order if (out[pid]["latest_season"] or display_season()) < display_season()]
        for pid, code in _main_clubs(db, retired).items():
            out[pid]["current_team"] = out[pid]["team_code"] = code

    return [out[pid] for pid in order]


def get_player_by_bdl_id(bdl_id: int) -> Optional[dict]:
    """Look up one player by their BallDontLie id. BDL ids are the
    foreign key on every BDL game / stat / play / PA payload, so
    the iOS Scores tab needs this reverse-lookup whenever it has a
    BDL player id and wants to navigate to a profile (which is
    keyed on our MLBAM `player_id`).

    Two-way players (Ohtani) have the same bdl_id stamped on both
    bio tables — return the batter row first, matching
    `get_player_by_id`'s precedence.

    Tiebreaker for multi-row matches on the same bdl_id (rare —
    happens when the mapping bootstrap stamped the same BDL id
    onto two MLBAM rows, e.g. a father/son name twin): prefer
    active players (`mlb_last_season IS NULL`) over retired ones,
    then prefer the most recent debut so the active half of a
    name-twin pair wins. A correct one-to-one mapping makes the
    ordering moot.
    """
    if not connection.db_available() or bdl_id is None:
        return None
    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    with connection.get_session() as db:
        for model, is_pitcher in [(_Player, False), (_Pitcher, True)]:
            row = (
                db.query(model)
                .filter(model.bdl_id == bdl_id)
                .order_by(
                    model.mlb_last_season.is_(None).desc(),
                    model.mlb_debut.desc(),
                )
                .first()
            )
            if row is None:
                continue
            team_display, team_code, latest_season = _latest_team_info(
                db, row.player_id, pitcher=is_pitcher
            )
            team_display, team_code = _shown_club(db, row.player_id, team_display, team_code, latest_season)
            return {
                "player_id":       row.player_id,
                "name":            row.name,
                "bbref_id":        row.bbref_id,
                "retro_id":        row.retro_id,
                "mlb_debut":       row.mlb_debut,
                "mlb_last_season": row.mlb_last_season,
                "current_team":    team_display,
                "team_code":       team_code,
                "latest_season":   latest_season,
                **_bio_dict(row, db),
            }
    return None


def get_player_by_id(player_id: int) -> Optional[dict]:
    """Look up one player by their MLB Stats API id (which is what
    our `player_id` column stores — MLBAM ids are the canonical key
    everywhere except the Lahman bridge). Returns the same
    PlayerSearchResult-shape `search_player` builds, so the iOS
    `PlayerProfileView` can drive off it directly. Used by the
    Scores tab when the user taps a player in a box score.

    For a player who sits in both tables (two-way players, or a pitcher
    carrying a stale batter row), `_choose_active_bio_row` prefers the
    active side so by-mlb-id navigation never returns a retired shadow row.
    """
    if not connection.db_available():
        return None
    with connection.get_session() as db:
        batter_row  = crud.get_player(db, player_id)
        pitcher_row = crud.get_pitcher(db, player_id)
        if batter_row is None and pitcher_row is None:
            return None
        row, is_pitcher = _choose_active_bio_row(batter_row, pitcher_row, db)
        team_display, team_code, latest_season = _latest_team_info(
            db, row.player_id, pitcher=is_pitcher
        )
        team_display, team_code = _shown_club(db, row.player_id, team_display, team_code, latest_season)
        return {
            "player_id":       row.player_id,
            "name":            row.name,
            "bbref_id":        row.bbref_id,
            "retro_id":        row.retro_id,
            "mlb_debut":       row.mlb_debut,
            "mlb_last_season": row.mlb_last_season,
            "current_team":    team_display,
            "team_code":       team_code,
            "latest_season":   latest_season,
            "is_pitcher":      is_pitcher,
            **_bio_dict(row, db),
        }


def get_current_stats(player_id: int) -> Optional[dict]:
    """Return current-season batting stats for a player, from PostgreSQL only."""
    if not connection.db_available():
        return None

    year = display_season()
    with connection.get_session() as db:
        season_rows = [r for r in crud.get_player_seasons(db, player_id) if r.year == year]
        if not season_rows:
            return None
        season = _db_row_to_season(season_rows[0])
        war_source.apply_to_seasons(db, player_id, [season], "hit")
        player = crud.get_player(db, player_id)
        name = player.name if player else None
        bio = _bio_dict(player, db)

    standard = {
        "name":    name,
        "team":    season.get("team"),
        "G":       season.get("G"),
        "PA":      season.get("PA"),
        "AB":      season.get("AB"),
        "R":       season.get("R"),
        "H":       season.get("H"),
        "doubles": season.get("doubles"),
        "triples": season.get("triples"),
        "HR":      season.get("HR"),
        "RBI":     season.get("RBI"),
        "BB":      season.get("BB"),
        "IBB":     season.get("IBB"),
        "HBP":     season.get("HBP"),
        "SO":      season.get("SO"),
        "SB":      season.get("SB"),
        "CS":      season.get("CS"),
        "SH":      season.get("SH"),
        "SF":      season.get("SF"),
        "GIDP":    season.get("GIDP"),
        "BA":      season.get("BA"),
        "OBP":     season.get("OBP"),
        "SLG":     season.get("SLG"),
        "OPS":     season.get("OPS"),
        "BABIP":   season.get("BABIP"),
        "ISO":     season.get("ISO"),
        "BB_pct":  season.get("BB_pct"),
        "K_pct":   season.get("K_pct"),
        "wOBA":    season.get("wOBA"),
    }
    advanced = {
        "WAR":            season.get("WAR"),
        "WAR_off":        season.get("WAR_off"),
        "WAR_def":        season.get("WAR_def"),
        # which WAR this is: the war_seasons method_version ("v1"), or None for the stored
        # Baseball-Reference figures (whose offense/defense don't add up, so the app hides them)
        "WAR_source":     war_source.active_version(),
        "WAA":            season.get("WAA"),
        "OPS_plus":       season.get("OPS_plus"),
        "runs_above_avg": season.get("runs_above_avg"),
        "runs_above_rep": season.get("runs_above_rep"),
    }

    return {
        "player_id":         player_id,
        "season":            year,
        "bio":               bio,
        "standard":          standard,
        "advanced":          advanced,
        # ISO-8601 UTC stamp of the nightly batch run that last
        # wrote this row. iOS uses it to decide whether a recent
        # box-score line is already in the DB (game started before
        # this stamp) or still missing (started after) and needs
        # to be folded onto the season totals at render time.
        "stats_last_updated": _iso_or_none(season.get("last_updated")),
    }


def _iso_or_none(value) -> Optional[str]:
    """Format a datetime as ISO-8601 with a trailing 'Z' if present;
    nil-pass-through otherwise. Used on the API response so iOS can
    decode straight into Date via `Date.ISO8601FormatStyle`."""
    if value is None:
        return None
    # SQLAlchemy returns naive UTC datetimes; tag the suffix
    # explicitly so the iOS decoder doesn't drift into local time.
    return value.replace(microsecond=0).isoformat() + "Z"


# ---------------------------------------------------------------------------
# League-leader detection for career stat tables
# ---------------------------------------------------------------------------
# Per-season "did this player lead the league / majors?" flags. The career
# endpoints attach a `leaders` dict per season row mapping stat label →
# "league" or "majors" so the iOS table can bold (league) and bold-italic
# (majors) the matching cell.
#
# Catalog entries: (api_label, db_column, sort_direction, qualifier)
#   - api_label is the dict key the iOS row looks up — also the user-facing
#     stat name. AVG / 2B / 3B differ from the DB column.
#   - sort_direction is "max" for higher-is-better stats and "min" for
#     ERA / WHIP where lower wins.
#   - qualifier is "PA" / "IP" / None and gates which rows are eligible
#     to "lead" — re-uses the same pro-rated thresholds as the leaderboard.
_LEADER_BATTING_STATS: list[tuple[str, str, str, Optional[str]]] = [
    # Rate / derived
    ("AVG",  "BA",       "max", "PA"),
    ("OBP",  "OBP",      "max", "PA"),
    ("SLG",  "SLG",      "max", "PA"),
    ("OPS",  "OPS",      "max", "PA"),
    ("OPS+", "OPS_plus", "max", "PA"),
    ("WAR",  "WAR",      "max", None),
    # Counting — primary
    ("HR",   "HR",       "max", None),
    ("RBI",  "RBI",      "max", None),
    ("R",    "R",        "max", None),
    ("H",    "H",        "max", None),
    ("2B",   "doubles",  "max", None),
    ("3B",   "triples",  "max", None),
    ("SB",   "SB",       "max", None),
    ("BB",   "BB",       "max", None),
    # Counting — secondary. bbref still tracks leaders for these even
    # when the leader-status is "anti-leading" (most strikeouts /
    # caught-stealings / GIDP) — mirror their convention so we bold
    # them the same way they do.
    ("SO",   "SO",       "max", None),
    ("CS",   "CS",       "max", None),
    ("HBP",  "HBP",      "max", None),
    ("SH",   "SH",       "max", None),
    ("SF",   "SF",       "max", None),
    ("IBB",  "IBB",      "max", None),
    ("GIDP", "GIDP",     "max", None),
    # TB is stored on player_seasons as of the column-add migration in
    # connection.py — the backfill keeps historical rows in sync. PA
    # qualifier per spec; can be loosened later if we want a separate
    # unqualified total-bases category.
    ("TB",   "TB",       "max", "PA"),
]
_LEADER_PITCHING_STATS: list[tuple[str, str, str, Optional[str]]] = [
    # Rate / derived — IP-qualified.
    ("ERA",   "ERA",      "min", "IP"),
    ("WHIP",  "WHIP",     "min", "IP"),
    ("FIP",   "FIP",      "min", "IP"),
    ("ERA+",  "ERA_plus", "max", "IP"),
    ("BB/9",  "BB_per9",  "min", "IP"),
    ("HR/9",  "HR_per9",  "min", "IP"),
    ("SO/9",  "K_per9",   "max", "IP"),
    ("WAR",   "WAR",      "max", None),
    # Counting — primary.
    ("W",     "W",        "max", None),
    ("SO",    "SO",       "max", None),
    ("SV",    "SV",       "max", None),
    ("IP",    "IP",       "max", None),
    ("GS",    "GS",       "max", None),
    ("CG",    "CG",       "max", None),
    ("SHO",   "SHO",      "max", None),
    # Counting — anti-leader / volume. bbref tracks them; we bold them
    # the same way (most losses, most ER allowed, etc.).
    ("L",     "L",        "max", None),
    ("ER",    "ER",       "max", None),
    ("HR",    "HR",       "max", None),
    ("BB",    "BB",       "max", None),
    ("IBB",   "IBB",      "max", None),
    ("HBP",   "HBP",      "max", None),
    ("BK",    "BK",       "max", None),
    ("WP",    "WP",       "max", None),
    ("BF",    "BFP",      "max", None),
    # H/9 and SO/BB are intentionally skipped — they're computed on
    # the iOS side from H/IP and SO/BB and aren't stored as columns
    # on pitcher_seasons, so the backend has no column to aggregate
    # against. W-L% similarly is computed from W and L.
]


def _leader_extremes(
    db,
    table,
    year: int,
    league: Optional[str],
    catalog: list[tuple[str, str, str, Optional[str]]],
    min_pa: int,
    min_ip: float,
) -> dict[str, object]:
    """One SQL pass that returns the {api_label → extreme value} for every
    stat in `catalog` over the given (year, league) slice. League=None
    targets the whole majors. Rate-stat extremes are computed only over
    rows that meet the PA / IP qualifier — `case` filters those rows
    inside the aggregate, so a single 1-AB pinch hitter never wins AVG.
    """
    selects = []
    ours = bool(war_source.active_version())
    for _, column_name, agg, qualifier in catalog:
        col = war_source.season_value_sql(table) if (ours and column_name == "WAR") else getattr(table, column_name)
        extreme_fn = func.max if agg == "max" else func.min
        if qualifier == "PA":
            expr = extreme_fn(case(
                (and_(table.PA.isnot(None), table.PA >= min_pa), col),
                else_=None,
            ))
        elif qualifier == "IP":
            expr = extreme_fn(case(
                (and_(table.IP.isnot(None), table.IP >= min_ip), col),
                else_=None,
            ))
        else:
            expr = extreme_fn(col)
        # Aliased with the DB column name so we can read each result by
        # attribute. SQL aliases must be valid identifiers — labels like
        # "2B" and "3B" can't be used directly.
        selects.append(expr.label(f"x_{column_name}"))

    q = db.query(*selects).select_from(table)
    if ours:
        q = q.outerjoin(_WarSeason, war_source.join_on(table))
    q = q.filter(table.year == year)
    if league:
        q = q.filter(table.league == league)
    row = q.one()
    return {
        api_label: getattr(row, f"x_{column_name}")
        for (api_label, column_name, _, _) in catalog
    }


def _season_leaders(
    db,
    season: dict,
    table,
    catalog: list[tuple[str, str, str, Optional[str]]],
    extremes_cache: dict,
    qualifier_cache: dict,
) -> dict[str, str]:
    """Return {api_label: 'league' | 'majors'} for every catalog stat the
    player tied or led that season. Empty dict for seasons missing year
    or league. Caches extremes per (year, league) and qualifier
    thresholds per year so a 22-season career resolves with at most
    `2 × seasons` extremes queries plus one qualifier query per year."""
    year   = season.get("year")
    league = season.get("league")
    if year is None:
        return {}

    if year not in qualifier_cache:
        qualifier_cache[year] = _qualifier_thresholds(db, year)
    min_pa, min_ip = qualifier_cache[year]

    def cached_extremes(scope_league: Optional[str]) -> dict:
        key = (year, scope_league or "__majors__")
        if key not in extremes_cache:
            extremes_cache[key] = _leader_extremes(
                db, table, year, scope_league, catalog, min_pa, min_ip,
            )
        return extremes_cache[key]

    league_extremes = cached_extremes(league) if league else {}
    majors_extremes = cached_extremes(None)

    leaders: dict[str, str] = {}
    eps = 1e-9
    for api_label, column_name, best, _ in catalog:
        # The season dict is built from the DB row, so key under the
        # column name. AVG / 2B / 3B store as BA / doubles / triples.
        raw_value = season.get(column_name)
        if raw_value is None:
            continue
        try:
            v = float(raw_value)
        except (TypeError, ValueError):
            continue
        # A league-high of 0 means nobody recorded the stat (sacrifice flies
        # before 1954), not that everyone led in it.
        if best == "max" and v == 0:
            continue
        majors_v = majors_extremes.get(api_label)
        league_v = league_extremes.get(api_label)
        if majors_v is not None and abs(v - float(majors_v)) <= eps:
            leaders[api_label] = "majors"
        elif league_v is not None and abs(v - float(league_v)) <= eps:
            leaders[api_label] = "league"
    return leaders


def recalculate_current_season_leaders(year: Optional[int] = None) -> dict:
    """Re-run the per-season leader-badge calculation for every
    current-season batter + pitcher row and report the result.

    Leader badges are NOT persisted — `_season_leaders` derives them
    at response time from live DB state plus the PA/IP qualifier. So a
    change in who qualifies (e.g. the PA backfill) only takes effect on
    the next uncached read. This function recomputes the badges across
    the whole current season in one pass — sharing the extremes /
    qualifier caches so it costs only a handful of aggregate queries —
    and returns per-stat leader counts so the change is verifiable. The
    caller is expected to clear the response cache afterward so live
    `/players/{id}/stats/career` reads recompute against the same data.
    """
    if not connection.db_available():
        return {"year": None, "batters": 0, "pitchers": 0, "badges": {}}
    if year is None:
        year = _current_year()

    badges: dict[str, int] = {}
    batters = 0
    pitchers = 0
    with connection.get_session() as db:
        extremes_cache: dict = {}
        qualifier_cache: dict = {}

        for row in db.query(_PlayerSeason).filter(_PlayerSeason.year == year).all():
            batters += 1
            s_ = _db_row_to_season(row)
            war_source.apply_to_seasons(db, row.player_id, [s_], "hit")
            led = _season_leaders(
                db, s_, _PlayerSeason,
                _LEADER_BATTING_STATS, extremes_cache, qualifier_cache,
            )
            for label in led:
                badges[label] = badges.get(label, 0) + 1

        for row in db.query(_PitcherSeason).filter(_PitcherSeason.year == year).all():
            pitchers += 1
            s_ = _db_pitcher_row_to_season(row)
            war_source.apply_to_seasons(db, row.player_id, [s_], "pit")
            led = _season_leaders(
                db, s_, _PitcherSeason,
                _LEADER_PITCHING_STATS, extremes_cache, qualifier_cache,
            )
            for label in led:
                badges[label] = badges.get(label, 0) + 1

    return {
        "year":     year,
        "batters":  batters,
        "pitchers": pitchers,
        "badges":   dict(sorted(badges.items())),
    }


def _played_season(row) -> bool:
    """False for a roster placeholder: a season row with a team and no games
    (`_apply_team_to_season_rows`), which is not a season of anyone's career."""
    return any((getattr(row, c, None) or 0) > 0 for c in ("G", "PA", "AB", "IP"))


def get_career_stats(player_id: int) -> Optional[dict]:
    """Return season-by-season batting stats for a player's career, from DB only."""
    if not connection.db_available():
        return None

    with connection.get_session() as db:
        rows = crud.get_player_seasons(db, player_id)
        if not rows:
            return None
        seasons = [_db_row_to_season(r) for r in sorted(rows, key=lambda r: r.year) if _played_season(r)]
        war_source.apply_to_seasons(db, player_id, seasons, "hit")
        player = crud.get_player(db, player_id)
        name = player.name if player else None
        bio = _bio_dict(player, db)

        # Compute league/majors leadership per season inside the
        # session — _season_leaders issues its SQL through `db`. Caches
        # are scoped per request so multi-year careers don't duplicate
        # year-level work.
        extremes_cache: dict = {}
        qualifier_cache: dict = {}
        for s in seasons:
            s["leaders"] = _season_leaders(
                db, s, _PlayerSeason, _LEADER_BATTING_STATS,
                extremes_cache, qualifier_cache,
            )

    career_totals = _batting_career_totals(seasons)

    return {
        "player_id":     player_id,
        "name":          name,
        "bio":           bio,
        "seasons":       seasons,
        "career_totals": career_totals,
    }


# The last season whose Baseball-Reference WAR we store. That fetch is gone, so a LATER
# season with games but no WAR is unknown, and so is any career WAR summed over it: None,
# never a short sum. A NULL in this season or earlier is "not rated" (clubs
# Baseball-Reference doesn't rate, placeholder rows with no games) and keeps reading as 0.
WAR_LAST_STORED_SEASON = 2026


def _war_total(seasons: list[dict], key: str) -> Optional[float]:
    """A career WAR figure (WAR, WAR_off, WAR_def) from season rows, by the
    WAR_LAST_STORED_SEASON rule (stored columns) or war_source's rule (our WAR)."""
    if war_source.active_version():
        return war_source.career_total(seasons, key)
    if any((s.get("year") or 0) > WAR_LAST_STORED_SEASON and (s.get("G") or 0) > 0
           and s.get(key) is None for s in seasons):
        return None
    return round(sum((s.get(key) or 0.0) for s in seasons), 1)


def _batting_career_totals(seasons: list[dict]) -> dict:
    """Aggregate season-level batting rows into a `career_totals`
    dict. Counting stats are linear sums; rate stats come off the
    aggregated counting stats (the only correct way — averaging
    per-season rates would double-weight short seasons). Career
    OPS+ is the PA-weighted average across seasons where OPS+ is
    populated, matching bref's career-page convention. Seasons
    without counting stats (the leader / placeholder rows) are
    excluded from the sum block."""
    seasons_with_counting = [s for s in seasons if s.get("H") is not None]
    totals: dict = {
        "seasons": len(seasons),
        "WAR":     _war_total(seasons, "WAR"),
        "WAR_off": _war_total(seasons, "WAR_off"),
        "WAR_def": _war_total(seasons, "WAR_def"),
        "WAR_source": war_source.active_version(),
    }
    if not seasons_with_counting:
        return totals

    g   = int(sum(s.get("G")   or 0 for s in seasons_with_counting))
    h   = int(sum(s.get("H")   or 0 for s in seasons_with_counting))
    hr  = int(sum(s.get("HR")  or 0 for s in seasons_with_counting))
    rbi = int(sum(s.get("RBI") or 0 for s in seasons_with_counting))
    ab  = int(sum(s.get("AB")  or 0 for s in seasons_with_counting))
    bb  = int(sum(s.get("BB")  or 0 for s in seasons_with_counting))
    hbp = int(sum(s.get("HBP") or 0 for s in seasons_with_counting))
    sf  = int(sum(s.get("SF")  or 0 for s in seasons_with_counting))
    tb  = int(sum(s.get("TB")  or 0 for s in seasons_with_counting))

    totals["G"]   = g
    totals["H"]   = h
    totals["HR"]  = hr
    totals["RBI"] = rbi

    if ab > 0:
        totals["AVG"] = round(h / ab, 3)
        totals["SLG"] = round(tb / ab, 3) if tb else None
    # A CURRENT-season HBP or SF left NULL by the activity rule is unknown, so
    # career OBP (and OPS) is too — never computed from a short denominator.
    # Past-season NULLs are "not recorded" and keep reading as 0.
    cy = display_season()
    unknown_obp = any((s.get("year") or 0) >= cy and (s.get("HBP") is None or s.get("SF") is None)
                      for s in seasons_with_counting)
    obp_den = ab + bb + hbp + sf
    if obp_den > 0 and not unknown_obp:
        totals["OBP"] = round((h + bb + hbp) / obp_den, 3)
    if totals.get("OBP") is not None and totals.get("SLG") is not None:
        # From the unrounded parts: .374 + .555 can be .928.
        totals["OPS"] = round((h + bb + hbp) / obp_den + tb / ab, 3)

    # PA-weighted career OPS+ across seasons that have one. Bref's
    # actual career OPS+ formula uses career-level OBP/SLG vs PA-
    # weighted league OBP/SLG baselines — we don't store lgOBP /
    # lgSLG per season, so PA-weighting season OPS+ is the closest
    # approximation. Empirically lands within ~1 point for Bonds
    # (182.7 vs bref 182) and ~4 points low for Trout (168.6 vs
    # bref 173); the AB-weighted alternative drifts further from
    # bref on both, so PA-weighted is the best fit available.
    #
    # A season with at-bats but no OPS+ (before 1898 there are no game
    # scores to build a park factor from) makes the career figure
    # unknown rather than quietly covering part of the career. Negro
    # Leagues seasons don't count: they carry no OPS+ and are left out.
    num = 0.0
    den = 0.0
    career_known = True
    for s in seasons_with_counting:
        ops_plus = s.get("OPS_plus")
        pa = s.get("PA")
        if ops_plus is None:
            if (s.get("AB") or 0) > 0 and s.get("league") not in _NO_PLUS_LEAGUES:
                career_known = False
            continue
        if pa is not None and pa > 0:
            num += float(ops_plus) * float(pa)
            den += float(pa)
    if den > 0 and career_known:
        totals["OPS_plus"] = round(num / den, 1)

    return totals


def get_current_pitching_stats(player_id: int) -> Optional[dict]:
    """Return current-season pitching stats for a player, from PostgreSQL only."""
    if not connection.db_available():
        return None

    year = display_season()
    with connection.get_session() as db:
        season_rows = [r for r in crud.get_pitcher_seasons(db, player_id) if r.year == year]
        if not season_rows:
            return None
        season = _db_pitcher_row_to_season(season_rows[0])
        war_source.apply_to_seasons(db, player_id, [season], "pit")
        pitcher = crud.get_pitcher(db, player_id)
        name = pitcher.name if pitcher else None
        bio = _bio_dict(pitcher, db)

    standard = {
        "name":  name,
        "team":  season.get("team"),
        "G":     season.get("G"),
        "GS":    season.get("GS"),
        "CG":    season.get("CG"),
        "SHO":   season.get("SHO"),
        "GF":    season.get("GF"),
        # Coerce None → 0 here so the iOS client doesn't have to decide
        # whether "no W/L" means "no record" (rare) or "0 record"
        # (common — relievers, fresh callups). Either way 0 is the
        # right display.
        "W":     season.get("W") or 0,
        "L":     season.get("L") or 0,
        "SV":    season.get("SV"),
        "IP":    season.get("IP"),
        "BFP":   season.get("BFP"),
        "H":     season.get("H"),
        "R":     season.get("R"),
        "ER":    season.get("ER"),
        "HR":    season.get("HR"),
        "BB":    season.get("BB"),
        "IBB":   season.get("IBB"),
        "SO":    season.get("SO"),
        "HBP":   season.get("HBP"),
        "WP":    season.get("WP"),
        "BK":    season.get("BK"),
        "SH":    season.get("SH"),
        "SF":    season.get("SF"),
        "GIDP":  season.get("GIDP"),
        "ERA":   season.get("ERA"),
        "WHIP":  season.get("WHIP"),
        "FIP":   season.get("FIP"),
        "BAOpp": season.get("BAOpp"),
        "BABIP": season.get("BABIP"),
        "K_per9":  season.get("K_per9"),
        "BB_per9": season.get("BB_per9"),
        "HR_per9": season.get("HR_per9"),
    }
    advanced = {
        "WAR":            season.get("WAR"),
        "WAR_source":     war_source.active_version(),
        "WAA":            season.get("WAA"),
        "ERA_plus":       season.get("ERA_plus"),
        "runs_above_avg": season.get("runs_above_avg"),
        "runs_above_rep": season.get("runs_above_rep"),
    }

    return {
        "player_id":          player_id,
        "season":             year,
        "bio":                bio,
        "standard":           standard,
        "advanced":           advanced,
        "stats_last_updated": _iso_or_none(season.get("last_updated")),
    }


def get_career_pitching_stats(player_id: int) -> Optional[dict]:
    """Return season-by-season pitching stats for a player's career, from DB only."""
    if not connection.db_available():
        return None

    with connection.get_session() as db:
        rows = crud.get_pitcher_seasons(db, player_id)
        if not rows:
            return None
        seasons = [_db_pitcher_row_to_season(r) for r in sorted(rows, key=lambda r: r.year) if _played_season(r)]
        war_source.apply_to_seasons(db, player_id, seasons, "pit")
        pitcher = crud.get_pitcher(db, player_id)
        name = pitcher.name if pitcher else None
        bio = _bio_dict(pitcher, db)

        # See `get_career_stats` for the same leaders pattern.
        extremes_cache: dict = {}
        qualifier_cache: dict = {}
        for s in seasons:
            s["leaders"] = _season_leaders(
                db, s, _PitcherSeason, _LEADER_PITCHING_STATS,
                extremes_cache, qualifier_cache,
            )

    return {
        "player_id":     player_id,
        "name":          name,
        "bio":           bio,
        "seasons":       seasons,
        "career_totals": _pitching_career_totals(seasons),
    }


def _pitching_career_totals(seasons: list[dict]) -> dict:
    """Aggregate season-level pitcher rows into a `career_totals`
    dict. Standard counting stats are linear sums; ERA and WHIP
    come off summed ER / H / BB / IP (the only correct way for a
    rate aggregate). Career ERA+ is the ER-weighted average across
    seasons where ERA+ is populated — matches bref's career-page
    methodology, which boils down algebraically to
    Σ(ER × ERA+) / Σ(ER). An IP-weighted average overestimates
    badly for pitchers with extreme low-pERA peaks (Pedro Martinez
    came out at 170 vs bref's 154 under IP-weighting); the ER-
    weighted form lands at 154 because the dominant seasons that
    pump ERA+ also yield fewer earned runs, so they get less
    weight in the ratio."""
    totals: dict = {
        "seasons": len(seasons),
        "WAR":     _war_total(seasons, "WAR"),
        "WAR_source": war_source.active_version(),
        "IP":      round(sum((s.get("IP")  or 0.0) for s in seasons), 1),
        "SO":      int(sum(s.get("SO") or 0 for s in seasons)),
        "BB":      int(sum(s.get("BB") or 0 for s in seasons)),
        "W":       int(sum(s.get("W")  or 0 for s in seasons)),
        "L":       int(sum(s.get("L")  or 0 for s in seasons)),
    }

    ip = sum((s.get("IP") or 0.0) for s in seasons)
    er = sum((s.get("ER") or 0) for s in seasons)
    h  = sum((s.get("H")  or 0) for s in seasons)
    bb = totals["BB"]

    if ip > 0:
        totals["ERA"]  = round(9.0 * float(er) / float(ip), 2)
        totals["WHIP"] = round(float(bb + h) / float(ip), 2)

    # ER-weighted career ERA+. Use stored ER when present; fall
    # back to ER ≈ ERA × IP / 9 for the older rows whose ER column
    # was never backfilled. A season with innings and earned runs but
    # no ERA+ (before 1898) makes the career figure unknown, as for
    # OPS+; Negro Leagues seasons don't count.
    era_num = 0.0
    era_den = 0.0
    era_known = True
    for s in seasons:
        era_plus = s.get("ERA_plus")
        if era_plus is None:
            if ((s.get("IP") or 0) > 0 and (s.get("ER") or 0) > 0
                    and s.get("league") not in _NO_PLUS_LEAGUES):
                era_known = False
            continue
        season_er = s.get("ER")
        if season_er is None:
            season_ip = s.get("IP")
            season_era = s.get("ERA")
            if (season_ip is None or season_ip <= 0
                    or season_era is None):
                continue
            season_er = float(season_era) * float(season_ip) / 9.0
        if season_er <= 0:
            continue
        era_num += float(era_plus) * float(season_er)
        era_den += float(season_er)
    if era_den > 0 and era_known:
        totals["ERA_plus"] = round(era_num / era_den, 1)

    # Career FIP. Algebraically:
    #   season_FIP = (13·HR + 3·(BB+HBP) - 2·SO) / IP + season_C
    # so each season's implied FIP constant is
    #   season_C = season_FIP - (13·HR + 3·(BB+HBP) - 2·SO) / IP
    # The career-correct FIP applies an IP-weighted average of those
    # constants to career-summed components:
    #   career_FIP = career_numerator / Σ IP + Σ(season_C · IP) / Σ IP
    # That collapses to Σ(season_FIP · IP) / Σ IP — i.e. an
    # IP-weighted average of season FIP. Mathematically equivalent
    # to the components form, but skips the per-season constant
    # back-out so we don't need every counting stat populated.
    # Verified on Pedro: 2.92, matches bref/fangraphs' 2.91.
    fip_num = 0.0
    fip_den = 0.0
    for s in seasons:
        fip = s.get("FIP")
        season_ip = s.get("IP")
        if fip is None or season_ip is None or season_ip <= 0:
            continue
        fip_num += float(fip) * float(season_ip)
        fip_den += float(season_ip)
    if fip_den > 0:
        totals["FIP"] = round(fip_num / fip_den, 2)

    return totals


# ---------------------------------------------------------------------------
# Fielding / awards / postseason / teams — DB-only reads
# ---------------------------------------------------------------------------

def _row_to_dict(row, exclude=("player_id",)) -> dict:
    """Materialize a SQLAlchemy ORM row into a plain dict (call inside session)."""
    return {
        c.key: getattr(row, c.key)
        for c in row.__table__.columns
        if c.key not in exclude
    }


def get_fielding(player_id: int) -> list[dict]:
    if not connection.db_available():
        return []
    with connection.get_session() as db:
        rows = crud.get_player_fielding(db, player_id)
        return [_row_to_dict(r) for r in rows]


def get_awards(player_id: int) -> list[dict]:
    if not connection.db_available():
        return []
    with connection.get_session() as db:
        rows = crud.get_player_awards(db, player_id)
        return [_row_to_dict(r) for r in rows]


def get_allstar(player_id: int) -> list[dict]:
    if not connection.db_available():
        return []
    with connection.get_session() as db:
        rows = crud.get_player_allstar(db, player_id)
        return [_row_to_dict(r) for r in rows]


def get_award_shares(player_id: int) -> list[dict]:
    """All MVP / Cy Young / Rookie-of-the-Year vote-share rows for a
    player, sorted by year then award then rank."""
    if not connection.db_available():
        return []
    with connection.get_session() as db:
        rows = crud.get_player_award_shares(db, player_id)
        return [_row_to_dict(r) for r in rows]


# Names in `player_awards.award_name` that count as the canonical
# headline trophies. Kept here rather than in main.py so the
# endpoint layer stays a thin pass-through.
_HEADLINE_AWARD_NAMES: dict[str, str] = {
    "Most Valuable Player": "MVP",
    "Cy Young Award":       "CY Young",
    "Rookie of the Year":   "ROY",
    "Gold Glove":           "Gold Glove",
    "Silver Slugger":       "Silver Slugger",
    "World Series MVP":     "World Series MVP",
}


def get_player_awards_full(player_id: int) -> Optional[dict]:
    """Enriched awards payload for a player. Combines the raw
    `player_awards` and `player_allstar` arrays with two derived
    structures the iOS career table renders:

      • `headline_awards` — counts of the major trophies the player
        has won, plus All-Star appearance count. Zero-count entries
        are omitted.
      • `career_by_year` — one entry per season the player was active
        in awards data, carrying that year's award wins, All-Star
        flag, and MVP / Cy / ROY voting rank + points when present.
    """
    if not connection.db_available():
        return None

    raw_awards  = get_awards(player_id)
    raw_allstar = get_allstar(player_id)
    raw_shares  = get_award_shares(player_id)
    if not raw_awards and not raw_allstar and not raw_shares:
        return None

    # ---- headline counts ----
    counts: dict[str, int] = {}
    for a in raw_awards:
        canonical = _HEADLINE_AWARD_NAMES.get(a.get("award_name") or "")
        if canonical:
            counts[canonical] = counts.get(canonical, 0) + 1
    # All-Star appearances — count any row where the player was
    # selected (GP can be 0 if the player was named but didn't play;
    # the selection itself still counts as an All-Star appearance).
    counts["All-Star"] = len(raw_allstar)

    # World Series wins live in the postseason-team data rather than
    # `player_awards`, so we don't surface a WS count in this dict
    # today. The iOS career-row badge can light up "WS" off the
    # postseason endpoint later if/when that wiring lands.

    headline_awards = {k: v for k, v in counts.items() if v > 0}

    # ---- per-year aggregation ----
    by_year: dict[int, dict] = {}
    for a in raw_awards:
        y = a.get("year")
        if y is None:
            continue
        bucket = by_year.setdefault(y, {"year": y, "awards": [], "allstar": False, "votes": []})
        bucket["awards"].append({
            "award_name": a.get("award_name"),
            "league":     a.get("league"),
            "notes":      a.get("notes"),
            "tie":        a.get("tie"),
        })
    for s in raw_allstar:
        y = s.get("year")
        if y is None:
            continue
        bucket = by_year.setdefault(y, {"year": y, "awards": [], "allstar": False, "votes": []})
        bucket["allstar"] = True
    for sh in raw_shares:
        y = sh.get("year")
        if y is None:
            continue
        bucket = by_year.setdefault(y, {"year": y, "awards": [], "allstar": False, "votes": []})
        bucket["votes"].append({
            "award_id":   sh.get("award_id"),
            "league":     sh.get("league"),
            "rank":       sh.get("rank"),
            "points_won": sh.get("points_won"),
            "points_max": sh.get("points_max"),
            "votes_first": sh.get("votes_first"),
        })

    career_by_year = sorted(by_year.values(), key=lambda b: b["year"])

    return {
        "player_id":        player_id,
        "headline_awards":  headline_awards,
        "career_by_year":   career_by_year,
        "awards":           raw_awards,
        "allstar":          raw_allstar,
        "award_shares":     raw_shares,
    }


def _season_stats_for_voting(db, player_id: int, year: int, award_id: str) -> dict:
    """Compact stat block for one player-year, used as the row
    subtitle on AwardVotingView. Returns both batting and pitching
    sides — iOS picks one or both depending on which is non-null
    (two-way players like 2021 Ohtani get both).

    Pre-2022 NL pitchers had real plate appearances under the old
    no-DH rules — a PlayerSeason row will exist for them, but those
    50-or-150-ish PAs are pitcher-at-the-plate noise, not a real
    batting line. Suppress the batting side when the player is
    primarily a pitcher (meaningful IP) and the batting volume is
    below the two-way floor (200 PA — set high enough to exclude
    full-season starters like Greg Maddux at ~100–150 PA, low
    enough to admit anyone splitting their year). 2014 Kershaw and
    1995 Maddux → pitching only; 2021 Ohtani → both sides.

    Cy Young is a pitching-only award, so the batting block is
    always suppressed regardless of two-way status — even Ohtani's
    Cy Young row (hypothetical or real) renders pitching only.
    """
    bat = (
        db.query(_PlayerSeason)
        .filter(_PlayerSeason.player_id == player_id,
                _PlayerSeason.year == year)
        .first()
    )
    pit = (
        db.query(_PitcherSeason)
        .filter(_PitcherSeason.player_id == player_id,
                _PitcherSeason.year == year)
        .first()
    )

    is_meaningful_pitcher = pit is not None and (pit.IP or 0) > 10
    is_meaningful_batter  = bat is not None and (bat.PA or 0) >= 200

    # A pitcher who batted (sub-200 PA) loses the batting block so
    # the row doesn't show pitcher-at-plate stats next to his real
    # pitching line. A true two-way player keeps both. Cy Young
    # forces pitching-only — batting is irrelevant to that award.
    show_batting = (
        award_id != "CY Young"
        and bat is not None
        and (not is_meaningful_pitcher or is_meaningful_batter)
    )

    batting = None
    if show_batting:
        batting = {
            "AVG":     bat.BA,
            "HR":      bat.HR,
            "RBI":     bat.RBI,
            "WAR":     war_source.row_war(db, bat, "hit"),
            "PA":      bat.PA,
            "OPSplus": bat.OPS_plus,
        }

    pitching = None
    if pit is not None:
        pitching = {
            "ERA":     pit.ERA,
            "W":       pit.W,
            "L":       pit.L,
            "SO":      pit.SO,
            "WAR":     war_source.row_war(db, pit, "pit"),
            "IP":      pit.IP,
            "ERAplus": pit.ERA_plus,
        }

    return {"batting": batting, "pitching": pitching}


def get_award_voting(award_id: str, year: int, league: str) -> Optional[dict]:
    """Return the ranked voting leaderboard for a (award_id, year,
    league) tuple, each row carrying a full PlayerSearchResult-shaped
    `player` block so the iOS row can render the same chrome as the
    leaderboard / search rows and tap-to-profile reuses the existing
    PlayerProfileView entry point."""
    if not connection.db_available():
        return None
    with connection.get_session() as db:
        rows = crud.get_award_share_voting(db, award_id, year, league)
        if not rows:
            return None
        entries: list[dict] = []
        # The club each page opens under, as search shows it: his own, or his main one once retired.
        clubs = {r.player_id: _latest_team_info(db, r.player_id, pitcher=False) for r in rows}
        main = _main_clubs(db, [pid for pid, (_, _, last) in clubs.items()
                                if (last or display_season()) < display_season()])
        for r in rows:
            stats = _season_stats_for_voting(db, r.player_id, year, award_id)
            player_row = crud.get_player(db, r.player_id) or crud.get_pitcher(db, r.player_id)
            if player_row is None:
                continue
            team_display, team_code, latest_season = clubs[r.player_id]
            if r.player_id in main:
                team_display = team_code = main[r.player_id]
            entries.append({
                "rank":         r.rank,
                "points_won":   r.points_won,
                "points_max":   r.points_max,
                "votes_first":  r.votes_first,
                "season_stats": stats,
                "player": {
                    "player_id":       player_row.player_id,
                    "name":            player_row.name,
                    "bbref_id":        player_row.bbref_id,
                    "retro_id":        player_row.retro_id,
                    "mlb_debut":       player_row.mlb_debut,
                    "mlb_last_season": player_row.mlb_last_season,
                    "current_team":    team_display,
                    "team_code":       team_code,
                    "latest_season":   latest_season,
                    # Which side his page opens on: a pitcher is on the MVP
                    # and rookie ballots too, with only a pitching line.
                    "is_pitcher":      award_id == "CY Young" or (
                        stats["pitching"] is not None and stats["batting"] is None),
                    **_bio_dict(player_row, db),
                },
            })
    return {
        "award_id": award_id,
        "year":     year,
        "league":   league,
        "entries":  entries,
    }


# League display order for the /awards/available picker metadata — AL, NL,
# then ML (the pre-split single-league bucket) last.
_AWARD_LEAGUE_ORDER = {"AL": 0, "NL": 1, "ML": 2}

# Preferred award ordering in the picker response, independent of how the
# distinct query happens to return them.
_AWARD_DISPLAY_ORDER = ["MVP", "CY Young", "ROY"]


def get_awards_available(award_ids) -> dict:
    """Distinct (award, year, league) voting combinations that exist, grouped
    for picker construction. Restricted to `award_ids` (the awards the
    /awards/voting breakdown can render). For each award returns its overall
    league set, min/max year, and a newest-first per-year list of which
    leagues have data that year — the per-year league lists capture the
    ML→AL/NL split, so a picker never offers an empty (award, year, league)."""
    if not connection.db_available():
        return {"awards": []}
    with connection.get_session() as db:
        combos = crud.get_award_share_combos(db, award_ids)

    # award_id -> {year -> set(leagues)}
    by_award: dict[str, dict[int, set]] = {}
    for award_id, year, league in combos:
        by_award.setdefault(award_id, {}).setdefault(year, set()).add(league)

    def _sorted_leagues(leagues) -> list:
        return sorted(leagues, key=lambda lg: _AWARD_LEAGUE_ORDER.get(lg, 99))

    def _award_sort_key(award_id: str) -> int:
        return (_AWARD_DISPLAY_ORDER.index(award_id)
                if award_id in _AWARD_DISPLAY_ORDER else len(_AWARD_DISPLAY_ORDER))

    awards_out: list[dict] = []
    for award_id in sorted(by_award, key=_award_sort_key):
        year_map = by_award[award_id]
        # Newest year first.
        entries = [
            {"year": yr, "leagues": _sorted_leagues(year_map[yr])}
            for yr in sorted(year_map, reverse=True)
        ]
        overall_leagues = set().union(*year_map.values())
        awards_out.append({
            "award":    award_id,
            "leagues":  _sorted_leagues(overall_leagues),
            "min_year": min(year_map),
            "max_year": max(year_map),
            "entries":  entries,
        })

    return {"awards": awards_out}


def get_hof(player_id: int) -> Optional[dict]:
    """Return Hall of Fame summary + full voting history for a player.
    None if there are no HOF ballot rows for them."""
    if not connection.db_available():
        return None
    with connection.get_session() as db:
        rows = crud.get_player_hof(db, player_id)
        if not rows:
            return None
        history = [_row_to_dict(r) for r in rows]
        is_hof, hof_year = _hof_summary(db, player_id)
    return {
        "player_id":       player_id,
        "is_hof":          is_hof,
        "hof_year":        hof_year,
        "voting_history":  history,
    }


# Shared HTTP timeout for the BallDontLie helper. (The old MLB
# Stats API base URL + helper + team-id map were removed in the
# App-Store-compliance cleanup — BDL is now the only external
# stats data source.)
_BDL_HTTP_TIMEOUT = 30


# ---------------------------------------------------------------------------
# BallDontLie API — migration target. Independent ID space (BDL has its
# own integer ids for players/teams/games — they do NOT match MLBAM ids),
# so a one-shot bootstrap stamps the mapping onto our `bdl_id` columns
# before any production read-path traffic moves over.
# ---------------------------------------------------------------------------

_BDL_API_BASE = "https://api.balldontlie.io/mlb/v1"
_BDL_RETRY_WAITS = (2.0, 6.0)           # seconds before the 2nd and 3rd tries (_bdl_get_json)
# Bare rate-limit floor BDL enforces (5 req/sec on the GOAT tier).
# Sleeping slightly over 1/5s between requests stays comfortably under
# the bucket and dodges the burst-counter 429s we hit during testing.
_BDL_RATE_LIMIT_SLEEP = 0.22

# Lahman code → BallDontLie team id. Full 30-team mapping verified
# via the `/admin/bdl-teams` discovery endpoint. BDL's ids are stable
# across seasons (one id per franchise, not per season-row), so this
# constant is the authoritative source — the matching `team_seasons.
# bdl_id` column stamped by `fetch_bdl_teams` is the same value, just
# kept on the DB side for SQL joins.
_BDL_TEAM_ID_MAP: dict[str, int] = {
    "ARI":  1, "ATL":  2, "BAL":  3, "BOS":  4, "CHN":  5,
    "CHA":  6, "CIN":  7, "CLE":  8, "COL":  9, "DET": 10,
    "HOU": 11, "KCA": 12, "LAA": 13, "LAN": 14, "MIA": 15,
    "MIL": 16, "MIN": 17, "NYN": 18, "NYA": 19, "ATH": 20,
    "PHI": 21, "PIT": 22, "SDN": 23, "SFN": 24, "SEA": 25,
    "SLN": 26, "TBA": 27, "TEX": 28, "TOR": 29, "WAS": 30,
}

# Inverse mapping for the read direction — BDL ships team ids on
# every game / stat / play / standings payload, and the iOS app +
# our DB key off Lahman codes. Generated from `_BDL_TEAM_ID_MAP` so
# the two can't drift; if a future BDL team is added (expansion,
# rebrand) only the forward dict needs editing.
_BDL_TO_LAHMAN_TEAM_MAP: dict[int, str] = {
    bdl_id: lahman for lahman, bdl_id in _BDL_TEAM_ID_MAP.items()
}


def _get_bdl_key() -> str:
    """Read the BDL API key from env. Raises a clear error so callers
    fail fast at Railway boot or per-request rather than silently
    sending unauthenticated requests (which BDL 401s on every endpoint).
    """
    key = os.environ.get("BDL_KEY")
    if not key:
        raise RuntimeError(
            "BDL_KEY environment variable is not set — BallDontLie "
            "endpoints require the GOAT-tier API key. Set BDL_KEY on "
            "Railway (and locally in `.env`) before calling any "
            "`/admin/bdl-*` or `/admin/build-bdl-*` endpoint."
        )
    return key


def _bdl_get_json(path: str, params: Optional[dict] = None) -> dict:
    """GET https://api.balldontlie.io/mlb/v1/{path}?... and return
    parsed JSON. Uses urllib (stdlib only, no `requests`) and adds
    the BDL_KEY Authorization header. Param-array shape (`foo[]`)
    is preserved through `doseq=True` so callers can pass list
    values directly.

    Note: BDL's published OpenAPI lies about array params on the
    /season_stats, /plays, and /plate_appearances endpoints (live
    API rejects `seasons[]=` and `game_ids[]=`; expects singular
    `season=` / `game_id=`). Callers must use the singular form on
    those routes — this helper doesn't disguise the difference.

    ⚠️ AND ON /games, AN UNSUPPORTED PARAM IS NOT REJECTED — IT IS IGNORED.
    That is the worse failure and it has to be checked for by hand, because the
    response is a normal 200 with a plausible body. Measured 2026-09-04:

      param combination                        | result
      -----------------------------------------|--------------------------------
      `dates[]` + `team_ids[]`                  | BOTH honoured
      `dates[]` alone                           | honoured
      `seasons[]` alone                         | honoured
      `seasons[]` + `team_ids[]`                | season honoured, TEAM IGNORED
      `team_ids[]` alone                        | IGNORED (games from 2000-2002)
      `start_date` / `end_date`, with or        | IGNORED, and they poison the
        without `team_ids[]`                    |   whole query with them

    So `team_ids[]` works ONLY alongside `dates[]`. `getTeamGames` on the client
    sends exactly that pair and is correct; do not "fix" it by adding a
    client-side team filter.

    ⚠️ THE FIRST VERSION OF THIS NOTE SAID FLATLY THAT `team_ids[]` IS IGNORED,
    AND THAT WAS WRONG. The probe that produced it paired `team_ids[]` with
    `start_date`/`end_date`, so the ignored date params degenerated the query
    and the blame landed on the team filter — which works. **Pairing a param
    under test with a silently-ignored one attributes the failure to whichever
    param you were suspicious of.** Vary one at a time against a known-narrow
    expectation, and assert on what comes BACK rather than on what was asked
    for.
    """
    qs  = urllib.parse.urlencode(params or {}, doseq=True)
    url = f"{_BDL_API_BASE}/{path.lstrip('/')}"
    if qs:
        url = f"{url}?{qs}"
    req = urllib.request.Request(url, headers={
        "Authorization": _get_bdl_key(),
        "User-Agent":    "baseball-stats-app/1.0",
        "Accept":        "application/json",
    })
    # ⚠️ RETRIED, A LITTLE. The key is shared (the app's requests and every nightly phase use it),
    # so a burst gets 429s; and a 5xx or a dropped connection is usually gone a moment later. Each
    # used to fail its whole caller on the first try — a night's game logs for a date, a player's
    # season line — and most callers turned that into "nothing there". Up to _BDL_RETRY_WAITS
    # pauses, honouring Retry-After; any other 4xx is an answer and is raised at once.
    last_exc: Optional[Exception] = None
    for attempt in range(len(_BDL_RETRY_WAITS) + 1):
        try:
            with urllib.request.urlopen(req, timeout=_BDL_HTTP_TIMEOUT) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if exc.code != 429 and exc.code < 500:
                raise
            last_exc = exc
            retry_after = exc.headers.get("Retry-After") if exc.headers else None
        except (urllib.error.URLError, TimeoutError, ConnectionError) as exc:
            last_exc = exc
            retry_after = None
        if attempt == len(_BDL_RETRY_WAITS):
            break
        try:
            wait = min(float(retry_after), 30.0) if retry_after else _BDL_RETRY_WAITS[attempt]
        except ValueError:
            wait = _BDL_RETRY_WAITS[attempt]
        log.warning("balldontlie %s: %s — retrying in %.0fs", path, last_exc, wait)
        time.sleep(wait)
    raise last_exc


def get_bdl_id_for_player(db, player_id: int, *, is_pitcher: bool) -> Optional[int]:
    """Look up `bdl_id` for a player in our DB by MLBAM player_id.
    The mapping is stamped per-side by `build_bdl_player_mapping`,
    so two-way players have an entry in both tables (Ohtani: same
    bdl_id on both sides). Returns None when the row exists but
    the mapping wasn't populated yet — caller should fall back to
    the MLB Stats API helper until the bootstrap finishes."""
    if is_pitcher:
        row = crud.get_pitcher(db, player_id)
    else:
        row = crud.get_player(db, player_id)
    return getattr(row, "bdl_id", None) if row else None


def _fetch_bdl_batch_stats(
    bdl_ids: list[int],
    year: int,
    batch_size: int = 50,
) -> dict[int, dict]:
    """Bulk-fetch season_stats for many players in one go. Splits
    `bdl_ids` into chunks of `batch_size` and issues one HTTP
    request per chunk (`player_ids[]=A&player_ids[]=B&...`),
    paginating each chunk's response if BDL ships a next_cursor.
    Returns `{bdl_id: raw_bdl_row}` — missing players (no current-
    season activity) are simply absent from the dict.

    Rate-limit: one `_BDL_RATE_LIMIT_SLEEP` between chunks instead
    of between players. A nightly walk of ~2,200 players collapses
    from ~8 minutes of sleep to ~10 seconds.

    Note on the API: BDL's live endpoint accepts `player_ids[]` as
    a repeated query param plus a singular `season=` (despite the
    OpenAPI spec advertising `seasons[]`).

    ⚠️ ONE ROW PER PLAYER IS NOT WHAT BDL SENDS. Once a player has played in
    the postseason he has a regular row AND a postseason row, in no
    guaranteed order, and `postseason=false` is silently ignored (only
    `postseason=true` filters). This used to keep whichever row came first,
    so the nightly and the daily catch-up could write a Wild Card line over a
    player's regular season. Rows are now grouped per player and the regular
    one chosen by `_regular_season_rows`; a player with only a postseason row
    is left out, like one with no activity."""
    out: dict[int, dict] = {}
    rows_by_pid: dict[int, list[dict]] = {}
    if not bdl_ids:
        return out

    # Deduplicate while preserving order; the same bdl_id appearing
    # twice would waste a slot in the chunk.
    seen: set[int] = set()
    unique_ids: list[int] = []
    for b in bdl_ids:
        if b is None or b in seen:
            continue
        seen.add(b)
        unique_ids.append(b)

    for start in range(0, len(unique_ids), batch_size):
        chunk = unique_ids[start:start + batch_size]
        cursor: Optional[str] = None
        while True:
            params: dict = {
                "player_ids[]": chunk,    # urlencoded with doseq=True
                "season":       year,
                "per_page":     100,
            }
            if cursor:
                params["cursor"] = cursor
            try:
                data = _bdl_get_json("season_stats", params)
            except Exception as exc:
                log.warning(
                    "BDL batch fetch failed for chunk starting at "
                    "%d (size %d): %s", start, len(chunk), exc,
                )
                break
            for row in data.get("data") or []:
                pid = (row.get("player") or {}).get("id")
                if pid is None:
                    continue
                try:
                    rows_by_pid.setdefault(int(pid), []).append(row)
                except (TypeError, ValueError):
                    continue
            cursor = (data.get("meta") or {}).get("next_cursor")
            if not cursor:
                break
        # Sleep between chunks, not between players.
        if start + batch_size < len(unique_ids):
            time.sleep(_BDL_RATE_LIMIT_SLEEP)

    for pid, rows in rows_by_pid.items():
        regular = _regular_season_rows(rows)
        if regular:
            out[pid] = regular[0]
    return out


def _parse_bdl_batter_row(s: dict) -> dict:
    """Normalize one BDL season_stats row to the `player_seasons`
    field shape. Keys BDL doesn't carry (PA, CS, IBB, HBP, SF, SH,
    GIDP) are omitted so the upsert path doesn't NULL them out.
    TB is recomputed locally from H/2B/3B/HR for consistency with
    the rest of the pipeline.

    ⚠️ `G` IS BALLDONTLIE'S NUMBER, VERBATIM, AND MUST STAY THAT WAY.
    The player profile decides whether to overlay recent finals onto this
    row by comparing this `G` against a DEDUPED COUNT OF OUR OWN GAMELOG
    ROWS — `gamelog_games` on `/batter-stats-at-date` and
    `/pitcher-record-at-date`. The difference is exactly how many games
    the aggregate is behind, and it works ONLY because the two sides have
    different provenance: this row from balldontlie's season aggregate,
    the gamelogs from per-game data.

    Computing `G` here from our own gamelogs instead would make the two
    numbers agree by construction. The comparison would then read zero
    forever, the overlay would never fire, and a stale season row would
    render as fact — a failure that looks exactly like everything
    working. Measured 2026-09-09: Bryce Miller sat at G=18 / ERA 4.01
    here while our gamelog held 19 rows, because balldontlie had not
    absorbed one of the previous night's games some 11 hours after it
    ended.
    """
    h  = _to_int(s.get("batting_h"))     or 0
    d2 = _to_int(s.get("batting_2b"))    or 0
    d3 = _to_int(s.get("batting_3b"))    or 0
    hr = _to_int(s.get("batting_hr"))    or 0
    return {
        "G":       _to_int(s.get("batting_gp")),
        "AB":      _to_int(s.get("batting_ab")),
        "R":       _to_int(s.get("batting_r")),
        "H":       _to_int(s.get("batting_h")),
        "doubles": _to_int(s.get("batting_2b")),
        "triples": _to_int(s.get("batting_3b")),
        "HR":      _to_int(s.get("batting_hr")),
        "RBI":     _to_int(s.get("batting_rbi")),
        "BB":      _to_int(s.get("batting_bb")),
        "SO":      _to_int(s.get("batting_so")),
        "SB":      _to_int(s.get("batting_sb")),
        "TB":      h + d2 + 2 * d3 + 3 * hr,
        "BA":      _safe_rate(s.get("batting_avg")),
        "OBP":     _safe_rate(s.get("batting_obp")),
        "SLG":     _safe_rate(s.get("batting_slg")),
        "OPS":     _safe_rate(s.get("batting_ops")),
        # No WAR: balldontlie's `batting_war` is Baseball-Reference's WAR,
        # and stored WAR is kept as it is, never refreshed.
    }


def _parse_bdl_pitcher_row(s: dict) -> dict:
    """Normalize one BDL season_stats row to the `pitcher_seasons`
    field shape. ERA / WHIP / K/9 are rounded to 2 dp at this
    boundary — BDL ships those with 4-decimal precision.

    `pitching_ip` arrives in MLB baseball notation (e.g. `22.2`
    meaning 22⅔ innings, NOT 22.2 decimal). Confirmed by re-
    deriving ERA from `pitching_er * 9 / IP` — only the baseball-
    notation interpretation matches BDL's own `pitching_era`.
    BDL also echoes the same value as true decimal in
    `fielding_fip` (their field name is a misnomer — it's the
    decimal IP, not Fielding-Independent Pitching). Run through
    `_ip_str_to_decimal` so the DB stores the true decimal
    (22.667) and downstream rate calcs aren't ~2% off.

    FIP is NOT taken from BDL — `_build_pitcher_season_entry`
    derives FIP from the HR/BB/SO components instead.

    ⚠️ `G` IS BALLDONTLIE'S NUMBER, VERBATIM, AND MUST STAY THAT WAY.
    The player profile decides whether to overlay recent finals onto this
    row by comparing this `G` against a DEDUPED COUNT OF OUR OWN GAMELOG
    ROWS — `gamelog_games` on `/batter-stats-at-date` and
    `/pitcher-record-at-date`. The difference is exactly how many games
    the aggregate is behind, and it works ONLY because the two sides have
    different provenance: this row from balldontlie's season aggregate,
    the gamelogs from per-game data.

    Computing `G` here from our own gamelogs instead would make the two
    numbers agree by construction. The comparison would then read zero
    forever, the overlay would never fire, and a stale season row would
    render as fact — a failure that looks exactly like everything
    working. Measured 2026-09-09: Bryce Miller sat at G=18 / ERA 4.01
    here while our gamelog held 19 rows, because balldontlie had not
    absorbed one of the previous night's games some 11 hours after it
    ended.
    """
    return {
        "G":      _to_int(s.get("pitching_gp")),
        "GS":     _to_int(s.get("pitching_gs")),
        "W":      _to_int(s.get("pitching_w")),
        "L":      _to_int(s.get("pitching_l")),
        "SV":     _to_int(s.get("pitching_sv")),
        "HLD":    _to_int(s.get("pitching_hld")),
        "IP":     _ip_str_to_decimal(s.get("pitching_ip")),
        "H":      _to_int(s.get("pitching_h")),
        "ER":     _to_int(s.get("pitching_er")),
        "HR":     _to_int(s.get("pitching_hr")),
        "BB":     _to_int(s.get("pitching_bb")),
        "SO":     _to_int(s.get("pitching_k")),
        "ERA":    _round_or_none(_safe_rate(s.get("pitching_era")), 2),
        "WHIP":   _round_or_none(_safe_rate(s.get("pitching_whip")), 2),
        "K_per9": _round_or_none(_safe_rate(s.get("pitching_k_per_9")), 2),
        # No WAR: see _parse_bdl_batter_row.
    }


def _round_or_none(v: Optional[float], digits: int) -> Optional[float]:
    """Round a numeric value to `digits` decimal places. None passes
    through so callers can chain `_round_or_none(_safe_rate(...), 2)`
    without losing the missing-data sentinel."""
    return round(v, digits) if v is not None else None


def fetch_bdl_player_bio(bdl_id: int) -> Optional[dict]:
    """`/players/{bdl_id}` → bio dict in the `crud.save_player` /
    `crud.save_pitcher` shape, EXCEPT for `player_id`. BDL ids are
    not MLBAM ids — the caller is responsible for resolving the
    MLBAM PK separately (typically by name search against MLB
    Stats API) before insert.

    Returns None on 404 / network failure. The returned dict
    carries `bdl_id` so the caller can stamp it on the bio row
    in the same insert.
    """
    if bdl_id is None:
        return None
    try:
        data = _bdl_get_json(f"players/{bdl_id}", {})
    except Exception:
        return None
    # BDL's `/players/{id}` returns the player object under `data`,
    # not in a list (unlike the listing endpoints).
    p = data.get("data") if isinstance(data.get("data"), dict) else None
    if p is None:
        # Older docs imply the object may sometimes come back at the
        # top level. Tolerate that shape too.
        if isinstance(data, dict) and data.get("id"):
            p = data
        else:
            return None
    return _parse_bdl_player_bio(p)


def _parse_bdl_player_bio(p: dict) -> dict:
    """Normalize a BDL player dict (from either `/players/{id}` or
    `/players/active`) into the bio-row shape `crud.save_player` /
    `crud.save_pitcher` expects. `player_id` is NOT included —
    caller fills it in once MLBAM is resolved.

    The returned dict carries `bdl_id` (so callers can stamp the
    column in the same insert) plus `_team_code` (Lahman code for
    the player's current team — caller uses it to write the
    current-year season-row team, then strips before insert)."""
    name = p.get("full_name") or f"Player {p.get('id')}"
    bats, throws = _parse_bdl_bats_throws(p.get("bats_throws"))
    height = _parse_bdl_height(p.get("height"))
    weight = _parse_bdl_weight(p.get("weight"))
    by, bm, bd = _parse_bdl_dob(p.get("dob"))
    city, state, country = _parse_bdl_birth_place(p.get("birth_place"))
    team_bdl_id = (p.get("team") or {}).get("id")
    team_code = _BDL_TO_LAHMAN_TEAM_MAP.get(team_bdl_id) if team_bdl_id else None

    return {
        "name":            name,
        "bbref_id":        None,
        "retro_id":        None,
        "mlb_debut":       _to_int(p.get("debut_year")),
        "mlb_last_season": None,
        "position":        p.get("position"),
        "bats":            bats,
        "throws":          throws,
        "height":          height,
        "weight":          weight,
        "birth_year":      by,
        "birth_month":     bm,
        "birth_day":       bd,
        "birth_city":      city,
        "birth_state":     state,
        "birth_country":   country,
        # BDL only ships year for debut; the column historically
        # stored a full ISO date from MLB Stats API. Leave nil and
        # rely on `mlb_debut` for the integer year.
        "debut":           None,
        "final_game":      None,
        "bdl_id":          p.get("id"),
        "_team_code":      team_code,
    }


def _insert_bio_for_mlbam(
    db,
    *,
    bdl_id: int,
    mlbam_id: int,
    lahman_code: Optional[str],
    current_year: int,
    context: str = "",
    team_from_bio: bool = False,
) -> Optional[str]:
    """Insert a new `players` or `pitchers` row for a KNOWN MLBAM id from
    the player's balldontlie bio, and stamp the current-year season row's
    team. Returns "pitcher" / "batter", or None on any failure.

    ⚠️ NO MLB STATS API CALL. The MLBAM id comes from the caller — the
    Chadwick matcher (`scripts/chadwick_catchup.py`) — and everything here
    is balldontlie plus our own tables. Keep it that way.
    """
    bio = fetch_bdl_player_bio(bdl_id)
    if bio is None:
        return None
    # The nightly passes the roster team it found the player on; the Chadwick
    # matcher has none and opts into the bio's current team instead.
    team_code = lahman_code or (bio.get("_team_code") if team_from_bio else None)
    bio.pop("_team_code", None)
    bio["player_id"] = mlbam_id
    raw_position = (bio.get("position") or "").strip().lower()
    is_pitcher = raw_position in _BDL_PITCHER_POSITIONS

    # ⚠️ CREATE ONLY. NEVER REWRITE SOMEBODY ELSE'S BIO.
    #
    # `crud.save_player` / `save_pitcher` upsert: on an existing row they
    # overwrite every non-null field. The nightly reaches its target by NAME
    # alone, so when the name search lands on the wrong man that upsert
    # rewrites a real person's identity — it replaced a 1920 Negro Leagues
    # second baseman's birth date with a 2004 one, night after night, and the
    # only trace was a career that spanned a century.
    #
    # Creating a row for a player we have never seen is what this is for.
    # Silently restating who an existing player is never was, and a wrong
    # answer here is invisible: the row still reads like a person.
    from database.models import Pitcher as _BioPitcher
    from database.models import Player as _BioPlayer
    existing = (
        db.query(_BioPitcher).filter(_BioPitcher.player_id == mlbam_id).first()
        or db.query(_BioPlayer).filter(_BioPlayer.player_id == mlbam_id).first()
    )
    if existing is not None:
        log.warning(
            "_insert_bio_for_mlbam(bdl_id=%d%s): MLBAM %d ALREADY HAS a bio "
            "(%r, born %s). Refusing to overwrite it — the player stays "
            "unmapped for an operator to resolve.",
            bdl_id, f", {context}" if context else "", mlbam_id,
            existing.name, existing.birth_year,
        )
        return None
    try:
        if is_pitcher:
            crud.save_pitcher(db, bio)
        else:
            crud.save_player(db, bio)
    except Exception as exc:
        log.error(
            "_insert_bio_for_mlbam(bdl_id=%d, mlbam=%d): save failed: %s",
            bdl_id, mlbam_id, exc,
        )
        return None
    if team_code:
        try:
            _apply_team_to_season_rows(
                db,
                player_id=mlbam_id,
                year=current_year,
                abbr=team_code,
                create_pitcher=is_pitcher,
                create_batter=not is_pitcher,
            )
        except Exception as exc:
            log.warning(
                "_insert_bio_for_mlbam(%d): team-stamp failed: %s",
                mlbam_id, exc,
            )
    return "pitcher" if is_pitcher else "batter"


# -----------------------------------------------------------------------------
# BDL-to-DB candidate scoring (diagnostic only — see
# `test_bdl_mapping` and `/admin/test-bdl-mapping`)
# -----------------------------------------------------------------------------
# These helpers exist to drive a read-only walk of BDL active rosters
# that scores potential matches against our `players` / `pitchers`
# tables WITHOUT writing anything. The scoring rubric (DOB + name
# + role + active status) is what we'll plumb into the actual
# mapping path once the report shows it's reliable enough.

_NICKNAME_MAP: dict[str, str] = {
    "mike":  "michael", "bill":  "william", "bob":   "robert",
    "jim":   "james",   "joe":   "joseph",  "tom":   "thomas",
    "nick":  "nicholas","alex":  "alexander","will": "william",
    "ben":   "benjamin","dan":   "daniel",  "matt":  "matthew",
    "chris": "christopher","andy":"andrew", "tony":  "anthony",
    "rick":  "richard", "rob":   "robert",  "brad":  "bradley",
}

_NAME_SUFFIXES = (" jr", " sr", " ii", " iii", " iv")


def _normalize_player_name(name: Optional[str]) -> str:
    """Lowercase, strip accents, drop punctuation + trailing
    suffixes. Used by the scoring rubric so "Fernández" matches
    "Fernandez" and "Tatis Jr." matches "Tatis"."""
    if not name:
        return ""
    s = unicodedata.normalize("NFD", name)
    s = "".join(c for c in s if unicodedata.category(c) != "Mn")
    s = s.lower().replace(".", "").replace(",", "")
    for suf in _NAME_SUFFIXES:
        if s.endswith(suf):
            s = s[: -len(suf)]
    return s.strip()


def _are_nickname_match(a: str, b: str) -> bool:
    """`("mike", "michael")` → True. Symmetric."""
    return (
        _NICKNAME_MAP.get(a) == b
        or _NICKNAME_MAP.get(b) == a
        or (a in _NICKNAME_MAP and b in _NICKNAME_MAP
            and _NICKNAME_MAP[a] == _NICKNAME_MAP[b])
    )


# Lower-case position strings BDL ships that mean "pitcher". Everything
# else is treated as a position-player slot.
#
# ⚠️ THE SPELLED-OUT FORMS ARE REAL. Most rows carry "RP"/"SP", but some
# carry "Pitcher", "Starting Pitcher" or "Relief Pitcher" (10 of 68 unmapped
# players on 2026-09-30, among them J.P. France, Christian Roa and Tyler
# Uberstine). This set once held only the codes, so a new bio for any of them
# was filed as a BATTER. It is the one definition: `_BDL_PITCHER_POSITION_LABELS`
# below, which had the full names all along, is now this same set.
_BDL_PITCHER_POSITIONS: set[str] = {
    "p", "sp", "rp", "cl",
    "pitcher", "starting pitcher", "relief pitcher",
}

# The scoring rubric's name for the same rule — ONE set, so the two can't
# drift apart again (they had: see `_BDL_PITCHER_POSITIONS`).
_BDL_PITCHER_POSITION_LABELS = _BDL_PITCHER_POSITIONS

_DB_PITCHER_POSITIONS = {"P", "SP", "RP"}


def _score_bdl_candidate(bdl_player: dict, db_player: dict) -> int:
    """Apply the five-signal rubric (DOB / last / first / role /
    active) to one candidate. Higher = better. Caller picks the
    top scorer per BDL player and gates on >=70."""
    score = 0
    # Signal 1: DOB match (+50). Strongest single signal.
    by, bm, bd = _parse_bdl_dob(bdl_player.get("dob"))
    if (by is not None and bm is not None and bd is not None
        and db_player.get("birth_year")  == by
        and db_player.get("birth_month") == bm
        and db_player.get("birth_day")   == bd):
        score += 50

    # Signal 2: last-name exact match (+20). Pre-normalized on
    # the DB side (the index key) so this is essentially a hash hit.
    bdl_last = _normalize_player_name(bdl_player.get("last_name"))
    db_last = db_player.get("_norm_last", "")
    if bdl_last and bdl_last == db_last:
        score += 20

    # Signal 3: first-name match (+15 exact, +8 nickname/initial).
    bdl_first = _normalize_player_name(bdl_player.get("first_name"))
    db_first  = db_player.get("_norm_first", "")
    if bdl_first and bdl_first == db_first:
        score += 15
    elif bdl_first and db_first:
        if bdl_first[0] == db_first[0] or _are_nickname_match(bdl_first, db_first):
            score += 8

    # Signal 4: role consistency (±10).
    raw_pos = (bdl_player.get("position") or "").strip().lower()
    bdl_is_pitcher = raw_pos in _BDL_PITCHER_POSITION_LABELS
    db_is_pitcher = (db_player.get("position") or "") in _DB_PITCHER_POSITIONS
    if bdl_is_pitcher == db_is_pitcher:
        score += 10
    else:
        score -= 10

    # Signal 5: active-status sanity (+10 active, -20 retired).
    # A DB row marked retired matching a current BDL roster
    # entry is suspicious — likely a name-twin collision
    # (Drew Smith dad-vs-son etc.) — so we penalize harder than
    # we reward the active-active case.
    #
    # ⚠️ "ACTIVE" MEANS "HAS A ROW FOR THIS SEASON", not "mlb_last_season is
    # NULL". That column was wrong in BOTH directions and this signal
    # inherited both. It only clears when a man appears on BDL's ACTIVE
    # roster, so it read 2025 for Emmet Sheehan through twenty-one 2026
    # appearances and scored him -20 as retired; and 33 rows carry a
    # `final_game` with a NULL here, scoring long-retired men +10.
    #
    # Measured over the 5,356 mapped rows on 2026-09-08: 174 flip -20 -> +10
    # (called retired, actually playing) and 12 flip +10 -> -20 (called
    # active, no current season). Of the 33, THIRTY keep +10 because they do
    # have a current-season row — the stale-`final_game` actives this could
    # have broken are unaffected — and the two that drop are Eliezer Alfonzo
    # and Hector Rodriguez, genuinely retired, whose misclassification here
    # is what let a name-twin collision through in the first place.
    latest = db_player.get("latest_season")
    if latest is not None:
        is_active = latest >= display_season()
    else:
        is_active = db_player.get("mlb_last_season") is None
    if is_active:
        score += 10
    else:
        score -= 20
    return score


def _build_bio_candidate_index(
    db,
) -> tuple[dict[str, list[dict]], set[int]]:
    """Build the `{normalized_last_name → [candidate]}` index used by
    both `test_bdl_mapping` (read-only diagnostic) and
    `sync_all_player_teams_from_rosters` (the write path that
    actually stamps `bdl_id` based on the score).

    Loads every row from both bio tables in two queries; each
    candidate dict carries the bio fields the scorer reads plus
    pre-normalized first/last names so the scoring inner loop is a
    hash lookup + arithmetic. Also returns `mapped_bdl_ids` — the
    set of bdl_ids already stamped somewhere in our DB, which the
    caller uses to skip BDL roster entries we've already matched.
    """
    from sqlalchemy import func as _func

    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player
    from database.models import PitcherSeason as _PitcherSeason
    from database.models import PlayerSeason as _PlayerSeason

    index: dict[str, list[dict]] = {}
    mapped_bdl_ids: set[int] = set()

    # Latest season row we hold per player, across BOTH season tables. Two
    # grouped queries, merged in memory — see `latest_season` on the
    # candidate dict for why the scorer needs it.
    latest_by_pid: dict[int, int] = {}
    for model in (_PlayerSeason, _PitcherSeason):
        for pid, yr in db.query(model.player_id, _func.max(model.year)).group_by(model.player_id).all():
            if pid is None or yr is None:
                continue
            pid = int(pid)
            if yr > latest_by_pid.get(pid, 0):
                latest_by_pid[pid] = int(yr)

    def _add(rows, side_pitcher: bool) -> None:
        for r in rows:
            if r.bdl_id is not None:
                mapped_bdl_ids.add(int(r.bdl_id))
            name = r.name or ""
            parts = name.split()
            last = parts[-1] if parts else ""
            first = parts[0] if parts else ""
            norm_last = _normalize_player_name(last)
            norm_first = _normalize_player_name(first)
            if not norm_last:
                continue
            index.setdefault(norm_last, []).append({
                "player_id":       int(r.player_id),
                "name":            name,
                "position":        r.position,
                "bdl_id":          r.bdl_id,
                "mlb_last_season": r.mlb_last_season,
                # Year of the most recent season row we hold. Signal 5 reads
                # this in preference to `mlb_last_season` — see the scorer.
                "latest_season":   latest_by_pid.get(int(r.player_id)),
                "birth_year":      r.birth_year,
                "birth_month":     r.birth_month,
                "birth_day":       r.birth_day,
                "_norm_last":      norm_last,
                "_norm_first":     norm_first,
                "_side":           "pitcher" if side_pitcher else "batter",
            })

    bat_rows = db.query(
        _Player.player_id, _Player.name, _Player.position,
        _Player.bdl_id, _Player.mlb_last_season,
        _Player.birth_year, _Player.birth_month, _Player.birth_day,
    ).all()
    pit_rows = db.query(
        _Pitcher.player_id, _Pitcher.name, _Pitcher.position,
        _Pitcher.bdl_id, _Pitcher.mlb_last_season,
        _Pitcher.birth_year, _Pitcher.birth_month, _Pitcher.birth_day,
    ).all()
    _add(bat_rows, side_pitcher=False)
    _add(pit_rows, side_pitcher=True)
    return index, mapped_bdl_ids


def test_bdl_mapping(current_year: int) -> dict:
    """READ-ONLY diagnostic. Walks all 30 BDL active rosters and
    scores each player against our `players` / `pitchers` tables
    using the five-signal rubric in `_score_bdl_candidate`.
    Reports how many players we could auto-match, how many tied
    (need review), and how many had no high-confidence candidate.
    No DB writes. Operator inspects the report to decide whether
    the rubric is reliable enough to drive an actual mapping pass.

    Classification per BDL player:
      * `already_mapped`   — bdl_id is already stamped in one of
        the bio tables (mostly the common case).
      * `auto_match`       — top score >= 70 AND strictly greater
        than the runner-up; safe to auto-map.
      * `needs_review`     — top score >= 70 but tied with the
        runner-up. Two equally plausible matches; operator must
        hand-resolve.
      * `low_confidence`   — top score < 70. Either no DB row for
        this player at all (he waits for the Chadwick mapping) or
        the rubric couldn't tell.
    """
    _get_bdl_key()
    with connection.get_session() as db:
        index, mapped_bdl_ids = _build_bio_candidate_index(db)

    auto_match:     list[dict] = []
    needs_review:   list[dict] = []
    low_confidence: list[dict] = []
    already_mapped_count = 0
    total = 0
    roster_errors: list[str] = []

    for lahman_code, bdl_team_id in _BDL_TEAM_ID_MAP.items():
        try:
            resp = _bdl_get_json(
                "players/active",
                {"team_ids[]": bdl_team_id, "per_page": 100},
            )
        except Exception as exc:
            log.warning(
                "test_bdl_mapping: %s active fetch failed: %s",
                lahman_code, exc,
            )
            roster_errors.append(lahman_code)
            continue
        for entry in (resp.get("data") or []):
            total += 1
            bdl_id = entry.get("id")
            if bdl_id is None:
                continue
            if int(bdl_id) in mapped_bdl_ids:
                already_mapped_count += 1
                continue
            norm_last = _normalize_player_name(entry.get("last_name"))
            candidates = index.get(norm_last, [])
            scored: list[tuple[int, dict]] = [
                (_score_bdl_candidate(entry, c), c)
                for c in candidates
            ]
            scored.sort(key=lambda x: x[0], reverse=True)
            top_score = scored[0][0] if scored else 0
            runner_up = scored[1][0] if len(scored) > 1 else 0
            top_candidate = scored[0][1] if scored else None
            detail = {
                "bdl_id":            bdl_id,
                "bdl_name":          entry.get("full_name"),
                "bdl_dob":           entry.get("dob"),
                "bdl_team":          lahman_code,
                "bdl_position":      entry.get("position"),
                "matched_player_id": (top_candidate or {}).get("player_id"),
                "matched_name":      (top_candidate or {}).get("name"),
                "matched_side":      (top_candidate or {}).get("_side"),
                "score":             top_score,
                "runner_up_score":   runner_up,
            }
            if top_score >= 70:
                if top_score > runner_up:
                    auto_match.append(detail)
                else:
                    needs_review.append(detail)
            else:
                low_confidence.append(detail)
        time.sleep(_BDL_RATE_LIMIT_SLEEP)

    return {
        "current_year":       current_year,
        "total_bdl_active":   total,
        "already_mapped":     already_mapped_count,
        "auto_match":         len(auto_match),
        "needs_review":       len(needs_review),
        "low_confidence":     len(low_confidence),
        "roster_fetch_errors": roster_errors,
        "details": {
            "auto_match":     auto_match,
            "needs_review":   needs_review,
            "low_confidence": low_confidence,
        },
    }


def _parse_bdl_bats_throws(s: Optional[str]) -> tuple[Optional[str], Optional[str]]:
    """\"R/R\" → (\"R\", \"R\"). Tolerant of whitespace and missing
    halves; returns (None, None) on unparseable input."""
    if not s or "/" not in s:
        return None, None
    parts = s.split("/", 1)
    a = parts[0].strip()
    b = parts[1].strip() if len(parts) > 1 else ""
    return (a or None, b or None)


def _parse_bdl_height(s: Optional[str]) -> Optional[int]:
    """`"6' 1\""` → 73 inches. None on unparseable."""
    if not s:
        return None
    cleaned = s.replace('"', "").strip()
    if "'" not in cleaned:
        return None
    feet_s, inches_s = cleaned.split("'", 1)
    try:
        feet = int(feet_s.strip())
        rest = inches_s.strip()
        inches = int(rest) if rest else 0
        return feet * 12 + inches
    except ValueError:
        return None


def _parse_bdl_weight(s: Optional[str]) -> Optional[int]:
    """`"235 lbs"` → 235. None on unparseable."""
    if not s:
        return None
    digits = "".join(ch for ch in s if ch.isdigit())
    if not digits:
        return None
    try:
        return int(digits)
    except ValueError:
        return None


def _parse_bdl_dob(s: Optional[str]) -> tuple[Optional[int], Optional[int], Optional[int]]:
    """A BDL date of birth → (year, month, day).

    ⚠️ BDL SHIPS THREE FORMATS AND THE FIELD ORDER DIFFERS BETWEEN TWO OF
    THEM. This function knew only the first and mangled or dropped the rest.

      "08/07/91"    M/D/YY    2-digit year, MONTH first  →  (1991, 8, 7)
      "18/2/2000"   D/M/YYYY  4-digit year, DAY first    →  (2000, 2, 18)
      "1999-09-23"  ISO                                  →  (1999, 9, 23)

    ⚠️ THE ORDER IS SETTLED BY THE DATA, NOT ASSUMED — it is the question
    anyone will re-ask. Counted over BDL's 12,803-player table on 2026-09-07:

      * Of the 10,742 four-digit-year records, 6,537 have a FIRST field
        greater than 12 and NONE have a second field greater than 12. Only
        day-first explains that; month-first is impossible.
      * Of the 788 two-digit-year records, NONE have a first field greater
        than 12, which is consistent with month-first and is the format this
        function was originally written against.

    The formats are not scattered at random — they track whether BDL
    considers the player active. Of 940 men on 2026 rosters, 936 are ISO;
    every historical player is four-digit. So the old code returned None for
    essentially every active player and a year in the 3800s for essentially
    every retired one, which is why `_score_bdl_candidate`'s DOB signal —
    "+50, the strongest single signal" — could almost never fire.

    The 2-digit Y2K split stays as it was: YY > 25 → 19xx, else 20xx.
    """
    if not s:
        return None, None, None
    text = s.strip()
    if not text:
        return None, None, None

    # ISO first — the form BDL uses for active players.
    if "-" in text:
        parts = text.split("-")
        if len(parts) != 3:
            return None, None, None
        try:
            return int(parts[0]), int(parts[1]), int(parts[2])
        except ValueError:
            return None, None, None

    if "/" not in text:
        return None, None, None
    parts = text.split("/")
    if len(parts) != 3:
        return None, None, None
    try:
        first = int(parts[0])
        second = int(parts[1])
        raw_year = parts[2]
        year_val = int(raw_year)
    except ValueError:
        return None, None, None

    if len(raw_year) == 4:
        # D/M/YYYY — day first. See the counts above.
        return year_val, second, first
    # M/D/YY — month first, with the Y2K window.
    year = (1900 + year_val) if year_val > 25 else (2000 + year_val)
    return year, first, second


def _parse_bdl_birth_place(
    s: Optional[str],
) -> tuple[Optional[str], Optional[str], Optional[str]]:
    """`"Vineland, NJ"` → (\"Vineland\", \"NJ\", \"USA\").
       `"Santo Domingo, Dominican Republic"` → (\"Santo Domingo\", None, \"Dominican Republic\").
       `"San Francisco de Macoris, Distrito Nacional, Dominican Republic"` → all three.
    Heuristic on the 2-token case: a 2-letter all-caps second
    token is a US state code; otherwise treat it as a country."""
    if not s:
        return None, None, None
    parts = [t.strip() for t in s.split(",") if t.strip()]
    if len(parts) >= 3:
        return parts[0], parts[1], parts[2]
    if len(parts) == 2:
        city, second = parts
        if len(second) == 2 and second.isupper() and second.isalpha():
            return city, second, "USA"
        return city, None, second
    if len(parts) == 1:
        return parts[0], None, None
    return None, None, None


def _fetch_bdl_batter_stats(bdl_id: int, year: int) -> Optional[dict]:
    """One-player convenience wrapper around `_fetch_bdl_batch_stats`
    + `_parse_bdl_batter_row`. Preserved for ad-hoc callers that
    only need a single player — the nightly pipeline uses the
    batch path directly to amortize the HTTP overhead."""
    if bdl_id is None:
        return None
    batch = _fetch_bdl_batch_stats([bdl_id], year)
    row = batch.get(int(bdl_id))
    return _parse_bdl_batter_row(row) if row else None


def _fetch_bdl_pitcher_stats(bdl_id: int, year: int) -> Optional[dict]:
    """Pitcher counterpart to `_fetch_bdl_batter_stats`."""
    if bdl_id is None:
        return None
    batch = _fetch_bdl_batch_stats([bdl_id], year)
    row = batch.get(int(bdl_id))
    return _parse_bdl_pitcher_row(row) if row else None


def fetch_bdl_teams() -> dict:
    """Walk BDL's /teams once and return the full list. Output shape
    is intended for human inspection — the caller hand-pastes the
    rows into `_BDL_TEAM_ID_MAP` after verifying the mapping against
    our Lahman codes. Also stamps `bdl_id` on every current-year row
    in `team_seasons` so the migration code path can resolve via DB
    lookup once the constant is filled in.

    The endpoint is paginated (default 25 per page); since there are
    only 30 teams, requesting per_page=50 gets them in one shot.
    """
    data = _bdl_get_json("teams", {"per_page": 50})
    teams = data.get("data") or []
    # Build a display list and (when possible) a Lahman-code suggestion.
    # Lahman uses bbref-style codes that differ from BDL's abbreviation
    # for ~6 franchises (BDL uses NYY/CHC/LAD/SDP/SFG/STL etc.; our DB
    # uses NYA/CHN/LAN/SDN/SFN/SLN). The reverse map below covers the
    # ones we know about; unknown abbreviations are echoed back so the
    # human reviewer can decide.
    _BDL_ABBR_TO_LAHMAN: dict[str, str] = {
        "ARI": "ARI", "ATL": "ATL", "BAL": "BAL", "BOS": "BOS",
        "CHC": "CHN", "CHW": "CHA", "CIN": "CIN", "CLE": "CLE",
        "COL": "COL", "DET": "DET", "HOU": "HOU", "KCR": "KCA",
        "LAA": "LAA", "LAD": "LAN", "MIA": "MIA", "MIL": "MIL",
        "MIN": "MIN", "NYM": "NYN", "NYY": "NYA", "OAK": "ATH",
        "ATH": "ATH", "PHI": "PHI", "PIT": "PIT", "SDP": "SDN",
        "SEA": "SEA", "SFG": "SFN", "STL": "SLN", "TBR": "TBA",
        "TEX": "TEX", "TOR": "TOR", "WSN": "WAS", "WSH": "WAS",
    }

    out: list[dict] = []
    for t in teams:
        abbr = t.get("abbreviation") or ""
        out.append({
            "bdl_id":         t.get("id"),
            "abbreviation":   abbr,
            "name":           t.get("name"),
            "display_name":   t.get("display_name"),
            "league":         t.get("league"),
            "division":       t.get("division"),
            "lahman_suggested": _BDL_ABBR_TO_LAHMAN.get(abbr.upper()),
        })
    out.sort(key=lambda x: x.get("abbreviation") or "")

    # Stamp current-year team_seasons rows so the runtime lookup also
    # works without waiting on a `_BDL_TEAM_ID_MAP` constant update.
    stamped = 0
    if connection.db_available():
        from database.models import TeamSeason as _TeamSeason
        year = _current_year()
        with connection.get_session() as db:
            for row in out:
                lahman = row.get("lahman_suggested")
                bdl_id = row.get("bdl_id")
                if not lahman or bdl_id is None:
                    continue
                # Stamp every season's row for this franchise — the
                # BDL team id is stable across years, so we don't
                # need to scope by `year`.
                updated = (
                    db.query(_TeamSeason)
                    .filter(_TeamSeason.team_id == lahman)
                    .update({_TeamSeason.bdl_id: bdl_id},
                            synchronize_session=False)
                )
                stamped += updated or 0
            db.commit()
        _ = year

    return {
        "count":    len(out),
        "teams":    out,
        "stamped":  stamped,
        "hint": (
            "Paste the (lahman_suggested → bdl_id) pairs into "
            "_BDL_TEAM_ID_MAP in data_service.py. Rows with "
            "`lahman_suggested=null` need manual mapping (rebrand or "
            "abbreviation BDL ships that we haven't seen before)."
        ),
    }


def build_bdl_player_mapping(since_year: int = 2010,
                             limit: Optional[int] = None) -> dict:
    """One-shot bootstrap: walk every player/pitcher in our DB whose
    `bdl_id` is still NULL (and whose career touches `since_year` or
    later), search BDL for their name, and stamp the matched BDL id.

    Match rule: exact full-name match (case-insensitive), with a
    position-side filter — batters match against BDL rows whose
    position is NOT pitcher-type (P / SP / RP / CL); pitchers match
    against rows whose position IS pitcher-type. Resolves the
    common "Will Smith catcher vs. Will Smith reliever" two-row case.

    Ambiguous matches (multiple BDL rows pass the side filter) are
    logged and skipped — the response includes them under
    `ambiguous` so a human can hand-resolve. Unmatched rows (zero
    BDL hits) appear under `unmatched`.

    Rate-limited at 1 request every `_BDL_RATE_LIMIT_SLEEP` seconds
    (≈4.5 req/sec, just below BDL's 5/sec ceiling). `limit` caps the
    number of DB rows processed per invocation so a single Railway
    request stays under the 5-minute timeout — caller can re-invoke
    to resume (the WHERE clause filters out already-stamped rows).
    """
    if not connection.db_available():
        return {"status": "no_db"}

    # Pre-flight the env var so we fail fast with a clear error
    # before scanning thousands of DB rows.
    _get_bdl_key()

    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    counts = {
        "batters_matched":   0,
        "pitchers_matched":  0,
        "batters_unmatched": 0,
        "pitchers_unmatched": 0,
        "batters_ambiguous": 0,
        "pitchers_ambiguous": 0,
        "bdl_lookups":       0,
        "refused_already_owned": 0,
    }
    ambiguous: list[dict] = []
    unmatched: list[dict] = []
    processed = 0

    with connection.get_session() as db:
        batter_rows = (
            db.query(_Player)
            .filter(_Player.bdl_id.is_(None))
            .filter(_Player.mlb_debut.isnot(None))
            .filter(_Player.mlb_debut >= since_year)
            .order_by(_Player.player_id)
            .all()
        )
        pitcher_rows = (
            db.query(_Pitcher)
            .filter(_Pitcher.bdl_id.is_(None))
            .filter(_Pitcher.mlb_debut.isnot(None))
            .filter(_Pitcher.mlb_debut >= since_year)
            .order_by(_Pitcher.player_id)
            .all()
        )

        for row, side in [(r, "batter")  for r in batter_rows] + \
                         [(r, "pitcher") for r in pitcher_rows]:
            if limit is not None and processed >= limit:
                break
            processed += 1

            bdl_id, status, candidates = _bdl_match_one_player(
                full_name=row.name,
                side=side,
                mlb_debut=row.mlb_debut,
            )
            counts["bdl_lookups"] += 1

            if status == "matched" and (_bdl_id_owners(db, bdl_id) - {row.player_id}):
                # ⚠️ ALREADY OURS. The match is by name and side only, and this walk
                # covers rows with NO bdl_id — a retired namesake, a pitcher's
                # phantom batter row. The real man usually holds the id already;
                # stamping it again puts his line on both. Report, don't stamp.
                counts["refused_already_owned"] += 1
                ambiguous.append({
                    "player_id":  row.player_id,
                    "name":       row.name,
                    "side":       side,
                    "reason":     f"bdl_id {bdl_id} already belongs to "
                                  f"{sorted(_bdl_id_owners(db, bdl_id) - {row.player_id})}",
                })
            elif status == "matched":
                row.bdl_id = bdl_id
                db.flush()   # the next row's ownership check must see this stamp
                counts[f"{'batters' if side == 'batter' else 'pitchers'}_matched"] += 1
            elif status == "ambiguous":
                counts[f"{'batters' if side == 'batter' else 'pitchers'}_ambiguous"] += 1
                ambiguous.append({
                    "player_id":  row.player_id,
                    "name":       row.name,
                    "side":       side,
                    "candidates": candidates,
                })
            else:  # unmatched
                counts[f"{'batters' if side == 'batter' else 'pitchers'}_unmatched"] += 1
                if len(unmatched) < 100:
                    unmatched.append({
                        "player_id": row.player_id,
                        "name":      row.name,
                        "side":      side,
                    })

            time.sleep(_BDL_RATE_LIMIT_SLEEP)

        db.commit()

    return {
        "status":     "ok",
        "since_year": since_year,
        "processed":  processed,
        "remaining_batters_estimate":  max(0, len(batter_rows)  - processed),
        "remaining_pitchers_estimate": max(0, len(pitcher_rows) - max(0, processed - len(batter_rows))),
        "counts":     counts,
        # Cap the response payload — we only need a sample to debug
        # the run; the full unmatched list would otherwise balloon
        # for first-time runs across thousands of historical players.
        "ambiguous":  ambiguous[:200],
        "unmatched":  unmatched,
    }


def get_bdl_mapping_status(since_year: int = 2002) -> dict:
    """Reporting view of `players.bdl_id` / `pitchers.bdl_id`
    coverage. Used between bootstrap calls to see how much of the
    mapping is done and whether the matched rows look right.

    Sections:
      `coverage`  — total / mapped / unmapped per table for rows
                    whose `mlb_debut >= since_year`, plus a percent.
      `spot_checks` — hand-picked active stars with their expected
                      BDL ids when known. Compares stamped vs
                      expected and flags mismatches.
      `recent_sample` — 10 random-ish rows from debut >= 2020 so
                        the operator can eyeball that real names
                        line up with sane BDL ids.
    """
    if not connection.db_available():
        return {"status": "no_db"}

    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    coverage: dict[str, dict] = {}
    spot_checks: list[dict] = []
    recent_sample: list[dict] = []

    # Spot-check targets — flagging an expected BDL id where we know
    # it (Trout was verified by the migration audit). The rest are
    # left as "expected: null" so we can fill them in after the
    # mapping run confirms them.
    targets: list[dict] = [
        {"mlbam_id": 545361, "name": "Mike Trout",            "expected_bdl_id": 3403},
        {"mlbam_id": 660271, "name": "Shohei Ohtani",         "expected_bdl_id": None},
        {"mlbam_id": 518692, "name": "Freddie Freeman",       "expected_bdl_id": None},
        {"mlbam_id": 665489, "name": "Vladimir Guerrero Jr.", "expected_bdl_id": None},
        {"mlbam_id": 677951, "name": "Bobby Witt Jr.",        "expected_bdl_id": None},
    ]

    with connection.get_session() as db:
        for model, label in [(_Player, "players"), (_Pitcher, "pitchers")]:
            total = (
                db.query(func.count(model.player_id))
                .filter(model.mlb_debut.isnot(None))
                .filter(model.mlb_debut >= since_year)
                .scalar() or 0
            )
            mapped = (
                db.query(func.count(model.player_id))
                .filter(model.mlb_debut.isnot(None))
                .filter(model.mlb_debut >= since_year)
                .filter(model.bdl_id.isnot(None))
                .scalar() or 0
            )
            coverage[label] = {
                "total":    total,
                "mapped":   mapped,
                "unmapped": total - mapped,
                "match_pct": (
                    round(100.0 * mapped / total, 1) if total else None
                ),
            }

        # Spot-checks read whichever table the player lives in — try
        # batter side first, fall back to pitcher side. Two-way
        # players (Ohtani) hit both; report both bdl_ids so a
        # mismatch between sides is visible.
        for t in targets:
            pid = t["mlbam_id"]
            bat = db.get(_Player,  pid)
            pit = db.get(_Pitcher, pid)
            row = {
                "mlbam_id":         pid,
                "name":             t["name"],
                "expected_bdl_id":  t["expected_bdl_id"],
                "in_players":       bat is not None,
                "in_pitchers":      pit is not None,
                "batter_bdl_id":    getattr(bat, "bdl_id", None) if bat else None,
                "pitcher_bdl_id":   getattr(pit, "bdl_id", None) if pit else None,
                "db_name_batter":   bat.name if bat else None,
                "db_name_pitcher":  pit.name if pit else None,
            }
            actual = row["batter_bdl_id"] or row["pitcher_bdl_id"]
            row["status"] = (
                "missing_from_db" if bat is None and pit is None else
                "unmapped"        if actual is None else
                "match"           if (t["expected_bdl_id"] is None
                                       or actual == t["expected_bdl_id"]) else
                "mismatch"
            )
            spot_checks.append(row)

        # Recent sample — 10 modern (debut >= 2020) batters in
        # ascending player_id so the response is deterministic
        # across calls. Picking ascending rather than random keeps
        # the diff between successive status calls readable.
        sample_rows = (
            db.query(_Player.player_id, _Player.name,
                     _Player.bdl_id, _Player.mlb_debut)
            .filter(_Player.mlb_debut.isnot(None))
            .filter(_Player.mlb_debut >= 2020)
            .order_by(_Player.player_id)
            .limit(10)
            .all()
        )
        for r in sample_rows:
            recent_sample.append({
                "mlbam_id":  r.player_id,
                "name":      r.name,
                "bdl_id":    r.bdl_id,
                "mlb_debut": r.mlb_debut,
            })

    return {
        "status":        "ok",
        "since_year":    since_year,
        "coverage":      coverage,
        "spot_checks":   spot_checks,
        "recent_sample": recent_sample,
    }


# `_BDL_PITCHER_POSITIONS` — lower-case BDL position strings meaning
# "pitcher" — is defined once, above `_BDL_PITCHER_POSITION_LABELS`.

# Suffix tokens stripped during name normalization. BDL is inconsistent
# about including "Jr."/"Sr." — sometimes the canonical name carries
# the suffix (Bobby Witt Jr.), sometimes it doesn't. Stripping on both
# sides of the comparison sidesteps the difference.
_BDL_NAME_SUFFIXES: set[str] = {"jr", "sr", "ii", "iii", "iv", "v"}


def _normalize_bdl_name(s: str) -> str:
    """Aggressive normalization for BDL name matching. Strips accents
    (Peña → Pena), drops periods and apostrophes (J.J. → JJ,
    O'Brien → OBrien), removes trailing suffix tokens (Jr / II / III),
    lowercases, and collapses whitespace. Returns "" for empty input
    or for a name that's nothing but a suffix marker."""
    if not s:
        return ""
    nfd = unicodedata.normalize("NFD", s)
    s = "".join(c for c in nfd if not unicodedata.combining(c))
    s = s.replace(".", "").replace("'", "")
    tokens = [t for t in s.lower().split() if t not in _BDL_NAME_SUFFIXES]
    return " ".join(tokens)


def _bdl_search_token(full_name: str) -> str:
    """Pick a normalized last-name token for BDL's `search` param.
    Walks tokens right-to-left and returns the first one that
    survives suffix-stripping — so "Bobby Witt Jr." searches for
    "witt", not "jr". Falls back to the raw last token if every
    token is a suffix (shouldn't happen)."""
    tokens = full_name.strip().split() if full_name else []
    for t in reversed(tokens):
        normalized = _normalize_bdl_name(t)
        if normalized:
            return normalized
    return tokens[-1].lower() if tokens else ""


def _bdl_candidate_dict(p: dict) -> dict:
    """Shape one BDL player dict into the small inspection payload
    we surface in `ambiguous` / debug responses."""
    return {
        "bdl_id":    p.get("id"),
        "full_name": p.get("full_name"),
        "position":  p.get("position"),
        "team":      (p.get("team") or {}).get("abbreviation"),
        "debut":     p.get("debut_year"),
    }


def _bdl_is_pitcher(p: dict) -> bool:
    return (p.get("position") or "").strip().lower() in _BDL_PITCHER_POSITIONS


def _bdl_match_one_player(
    full_name: str,
    side: str,
    mlb_debut: Optional[int] = None,
) -> tuple[Optional[int], str, list[dict]]:
    """Returns (bdl_id, status, candidates) for a single name lookup.
    `status` is "matched" / "ambiguous" / "unmatched". `candidates`
    is the filtered list when ambiguous; otherwise empty.

    Strategy ladder — each tier is tried only if the previous didn't
    produce exactly one match:
      1. Exact case-insensitive `full_name` equality.
      2. Normalized equality — strips accents, periods, and suffix
         tokens on BOTH sides. Catches "Bobby Witt" vs "Bobby Witt
         Jr.", "Wily Mo Peña" vs "Wily Mo Pena", "J.J. Davis" vs
         "JJ Davis".
      3. Debut-year filter — when (2) still has multiple hits, keep
         only BDL rows whose `debut_year` is within ±2 of our
         `mlb_debut`. BDL's debut_year is off-by-one for some
         players (Trout: BDL 2010, actual 2011), so ±2 buys a year
         of slack on each side.

    Side filter (batter vs. pitcher) is applied AFTER strategies
    1–3 select candidates by name; this preserves the existing
    behavior of disambiguating same-name pairs (Will Smith C vs
    Will Smith RP) while letting the normalized search still work
    when a player's position-side is misclassified in BDL.
    """
    if not full_name:
        return None, "unmatched", []
    search_token = _bdl_search_token(full_name)
    if not search_token:
        return None, "unmatched", []

    try:
        data = _bdl_get_json("players", {
            "search":   search_token,
            "per_page": 100,
        })
    except Exception as exc:
        log.warning("BDL search failed for %r: %s", full_name, exc)
        return None, "unmatched", []

    results = data.get("data") or []
    if not results:
        return None, "unmatched", []

    target_exact = full_name.strip().lower()
    target_norm  = _normalize_bdl_name(full_name)

    # Strategy 1: exact name match.
    exact = [
        p for p in results
        if (p.get("full_name") or "").strip().lower() == target_exact
    ]

    # Strategy 2: normalized name match. Use as the canonical
    # candidate pool when the exact tier didn't already nail one.
    norm = [
        p for p in results
        if _normalize_bdl_name(p.get("full_name") or "") == target_norm
    ]
    # Union of the two — exact wins on duplicates, but in practice
    # exact ⊆ norm (anything exactly equal is also equal after
    # normalization), so `norm` is the canonical pool.
    candidates = norm if norm else exact

    if not candidates:
        return None, "unmatched", []

    # Side filter — batters take non-pitcher rows, pitchers take
    # pitcher rows. Falls back to the unfiltered set if the side
    # filter eliminated everything (BDL sometimes mislabels the
    # position on debut-season rookies).
    if side == "pitcher":
        side_matches = [p for p in candidates if _bdl_is_pitcher(p)]
    else:
        side_matches = [p for p in candidates if not _bdl_is_pitcher(p)]
    if not side_matches:
        side_matches = candidates

    if len(side_matches) == 1:
        return side_matches[0].get("id"), "matched", []

    # Strategy 3: debut-year filter. Only kicks in when we still
    # have multiple post-side-filter candidates and our DB carries
    # an mlb_debut for the row.
    if mlb_debut is not None and len(side_matches) > 1:
        year_matches = [
            p for p in side_matches
            if p.get("debut_year") is not None
            and abs(int(p["debut_year"]) - int(mlb_debut)) <= 2
        ]
        if len(year_matches) == 1:
            return year_matches[0].get("id"), "matched", []
        if year_matches:
            side_matches = year_matches  # narrow the ambiguous report

    return None, "ambiguous", [_bdl_candidate_dict(p) for p in side_matches]


def _safe_rate(v) -> Optional[float]:
    """Parse a rate stat string. Handles ".293" (leading-dot rates),
    "2.11" (ERA), "---" (zero-AB sentinel) — all formats either
    MLB Stats API or BallDontLie might ship. Returns None for
    anything unparseable."""
    if v is None or v == "" or v == "---":
        return None
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def sync_player_current_team(player_id: int) -> dict:
    """Reconcile `team` on the player's current-year season rows
    against BDL `/players/{bdl_id}`. Requires that the row has a
    `bdl_id` stamped — players without a BDL mapping are skipped
    with a `no_bdl_mapping` status. The bootstrap endpoint
    (`/admin/build-bdl-player-mapping`) covers the historical
    tail; this admin endpoint is for one-shot reconciliation of
    already-mapped active players.

    For newly-discovered MLBAM ids (e.g. a freshly-debuted
    rookie not yet in either bio table): there's no path here to
    bootstrap them without an MLB Stats API hop. The Phase 5
    roster-walk handles new BDL-side rookies; manual SQL or a
    future BDL-search endpoint covers MLBAM-side bootstraps.
    """
    year = _current_year()

    with connection.get_session() as db:
        existing_pit = crud.get_pitcher(db, player_id)
        existing_bat = crud.get_player(db, player_id)
    bdl_id = (getattr(existing_pit, "bdl_id", None)
              or getattr(existing_bat, "bdl_id", None))

    if bdl_id is None:
        log.warning(
            "sync_player_current_team: skipping player_id=%s — no bdl_id mapped",
            player_id,
        )
        return {
            "player_id": player_id,
            "status":    "no_bdl_mapping",
        }

    try:
        bdl_data = _bdl_get_json(f"players/{bdl_id}", {})
    except Exception as exc:
        return {"player_id": player_id, "status": f"bdl_fetch_failed: {exc}"}
    p = bdl_data.get("data") if isinstance(bdl_data.get("data"), dict) else bdl_data
    if not p or not p.get("id"):
        return {"player_id": player_id, "status": "not_found_in_bdl"}

    name = p.get("full_name")
    team_bdl_id = (p.get("team") or {}).get("id")
    lahman_code = _BDL_TO_LAHMAN_TEAM_MAP.get(team_bdl_id) if team_bdl_id else None
    if not lahman_code:
        return {
            "player_id": player_id,
            "status":    "no_current_team",
            "fullName":  name,
        }

    bio_created: Optional[str] = None
    cleared_last_season = False
    with connection.get_session() as db:
        in_pitchers = crud.get_pitcher(db, player_id) is not None
        in_players  = crud.get_player(db, player_id)  is not None

        # Bootstrap a missing bio from the BDL payload — both
        # existing bio tables had no row for this player_id, but
        # the BDL fetch confirms they're an active MLB player.
        if not in_pitchers and not in_players:
            bio = _parse_bdl_player_bio(p)
            bio.pop("_team_code", None)
            if bio.get("mlb_debut") is None:
                bio["mlb_debut"] = year
            bio["player_id"] = player_id
            position = (p.get("position") or "").strip().lower()
            if position in _BDL_PITCHER_POSITIONS:
                crud.save_pitcher(db, bio)
                in_pitchers = True
                bio_created = "pitcher"
            else:
                crud.save_player(db, bio)
                in_players = True
                bio_created = "batter"

        # Clear stale mlb_last_season — the player is on an active
        # roster right now, so any "retired in YYYY" value from
        # Lahman's `finalGame` is wrong.
        if in_pitchers:
            pit_row = crud.get_pitcher(db, player_id)
            if pit_row is not None and pit_row.mlb_last_season is not None:
                pit_row.mlb_last_season = None
                cleared_last_season = True
        if in_players:
            bat_row = crud.get_player(db, player_id)
            if bat_row is not None and bat_row.mlb_last_season is not None:
                bat_row.mlb_last_season = None
                cleared_last_season = True

        actions = _apply_team_to_season_rows(
            db,
            player_id=player_id,
            year=year,
            abbr=lahman_code,
            create_pitcher=in_pitchers,
            create_batter=in_players,
        )
        if actions or bio_created or cleared_last_season:
            db.commit()

    return {
        "player_id":           player_id,
        "fullName":            name,
        "new_team":            lahman_code,
        "team_name":           lahman_code,
        "source":              "bdl",
        "actions":             actions,
        "bio_created":         bio_created,
        "cleared_last_season": cleared_last_season,
        "status":              "ok" if (actions or bio_created or cleared_last_season) else "already_current",
    }


def _apply_team_to_season_rows(
    db,
    *,
    player_id: int,
    year: int,
    abbr: str,
    create_pitcher: bool,
    create_batter: bool,
) -> list[str]:
    """Shared mutation step for both single-player and bulk sync
    paths. Updates the existing current-year season rows when their
    `team` differs, or creates a minimal placeholder row (year +
    team only) when the bio table says the player exists but no
    season row has been written yet. Returns a flat list of strings
    describing what changed, suitable for the API response and
    nightly log.

    The flags decide which side(s) to touch: a pure pitcher gets a
    pitcher_seasons row only, a position player gets player_seasons,
    a two-way player gets both. The decision is keyed off bio-table
    presence rather than the roster position so two-way players
    don't lose their batter row to "this player is on the roster
    as a pitcher" inference.

    ⚠️ A player who has PLAYED this season (a stint row, either side) keeps
    his rows' team: a season row's team is the club he last played for, set
    by the nightly's `_fill_team_league` from the game logs (Isaac, option B,
    2026-12-01). Rewriting it with his roster club relabelled a finished
    season after every offseason move (Shawn Ross's 2026 read Toronto; he
    played for Pittsburgh). Only a row with no games yet takes the roster
    club; from Jan 1 the new season's rows carry an offseason move.
    """
    from sqlalchemy import text as _text
    actions: list[str] = []
    played = db.execute(_text(
        "SELECT EXISTS (SELECT 1 FROM player_season_stints WHERE player_id = :p AND year = :y) "
        "OR EXISTS (SELECT 1 FROM pitcher_season_stints WHERE player_id = :p AND year = :y)"),
        {"p": player_id, "y": year}).scalar()
    if create_pitcher:
        pit_row = (
            db.query(_PitcherSeason)
            .filter(_PitcherSeason.player_id == player_id,
                    _PitcherSeason.year == year)
            .first()
        )
        if pit_row is None:
            db.add(_PitcherSeason(player_id=player_id, year=year, team=abbr, source="bdl"))
            actions.append("pitcher_seasons:created")
        elif pit_row.team != abbr and not played:
            pit_row.team = abbr
            actions.append("pitcher_seasons:updated")
    if create_batter:
        bat_row = (
            db.query(_PlayerSeason)
            .filter(_PlayerSeason.player_id == player_id,
                    _PlayerSeason.year == year)
            .first()
        )
        if bat_row is None:
            db.add(_PlayerSeason(player_id=player_id, year=year, team=abbr, source="bdl"))
            actions.append("player_seasons:created")
        elif bat_row.team != abbr and not played:
            bat_row.team = abbr
            actions.append("player_seasons:updated")
    return actions


def sync_all_player_teams_from_rosters(current_year: int) -> dict:
    """Walk all 30 BDL active rosters and reconcile the `team`
    column on each player's current-year `pitcher_seasons` /
    `player_seasons` row. Also: stamps `bdl_id` on any in-DB
    player that didn't get one from the mapping bootstrap (by
    name match), clears `mlb_last_season` on returning players,
    and discovers brand-new players via BDL bio + MLB Stats API
    name search (we need the MLBAM PK).

    30 BDL API calls (one per team) instead of one-per-player —
    same correctness bar as `sync_player_current_team` for
    everyone currently on a 40-man, at one round trip per team.
    Rate-limited: `_BDL_RATE_LIMIT_SLEEP` between team calls.
    """
    _get_bdl_key()

    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    counts: dict[str, int] = {
        "pitcher_seasons:updated":  0,
        "pitcher_seasons:created":  0,
        "player_seasons:updated":   0,
        "player_seasons:created":   0,
        # Fresh-rookie discovery — BDL has them but our DB doesn't.
        # Bio comes from BDL; MLBAM PK from an MLB Stats API name
        # search (we can't insert without the PK).
        "pitchers_bio:created":     0,
        "players_bio:created":      0,
        # Discover-and-insert counters. Nothing increments the "created"
        # pair since the MLB Stats API name search was removed (see step 3
        # below): a new player now waits for the Chadwick mapping and is
        # counted in `awaiting_mapping`.
        "new_players_created":      0,
        "new_pitchers_created":     0,
        "new_players_failed":       0,
        "awaiting_mapping":         0,
        # `mlb_last_season` cleared on existing bios when the player
        # shows up on an active roster — Lahman's `finalGame` year
        # sticks around even after a player returns from a gap year.
        "pitchers_bio:reactivated": 0,
        "players_bio:reactivated":  0,
        # Stamped via name match — for rows in DB by MLBAM that
        # didn't get a bdl_id during the bootstrap mapping pass
        # (or new BDL ids the bootstrap never ran on).
        "bdl_id:stamped":           0,
        # The rubric found a same-named candidate and declined it, so we
        # created nothing. A non-zero count here is the signal to look:
        # these are the shapes name-twin collisions arrive in.
        "refused_name_twin":        0,
    }
    bio_failed: list[int] = []
    failed_teams: list[str] = []
    unresolved: list[dict] = []
    # Newly-created (side, mlbam_id) tuples — post-loop we'll fire
    # a same-season stats backfill for each. Done after the main
    # session commits because `backfill_player_seasons` opens its
    # own session and would otherwise miss our uncommitted inserts.
    new_discoveries: list[tuple[str, int]] = []

    with connection.get_session() as db:
        # Build the score-rubric candidate index ONCE up front. The
        # walk over 30 BDL active rosters reuses the same dict for
        # every lookup; rebuilding per-team would be N×.
        bio_index, _mapped_set = _build_bio_candidate_index(db)
        for lahman_code, bdl_team_id in _BDL_TEAM_ID_MAP.items():
            try:
                roster_resp = _bdl_get_json(
                    "players/active",
                    {"team_ids[]": bdl_team_id, "per_page": 100},
                )
            except Exception:
                failed_teams.append(lahman_code)
                continue

            for entry in roster_resp.get("data") or []:
                bdl_player_id = entry.get("id")
                if not bdl_player_id:
                    continue
                full_name = entry.get("full_name")

                # 1. Find existing rows by bdl_id (post-mapping
                #    primary key for BDL-keyed lookups).
                pit_row = (
                    db.query(_Pitcher)
                    .filter(_Pitcher.bdl_id == bdl_player_id)
                    .first()
                )
                bat_row = (
                    db.query(_Player)
                    .filter(_Player.bdl_id == bdl_player_id)
                    .first()
                )

                # 2. No bdl_id match — score every candidate whose
                #    normalized last name matches, then stamp
                #    bdl_id on the winner if the score clears the
                #    confidence bar. The rubric (DOB + first + last
                #    + role + active) handles the cases the old
                #    name-only `_stamp_bdl_id_by_name` got wrong:
                #    Jose Ramirez SP (retired, 1990 DOB) vs Jose
                #    Ramirez 3B (active, 1992 DOB) now resolves to
                #    the 3B; Drew Smith dad-vs-son separates on
                #    DOB; etc. Candidates whose `bdl_id` is already
                #    set are excluded — we're filling holes, not
                #    overwriting existing stamps.
                # Set when the rubric HAD candidates and still declined
                # them. That is a collision warning, not a miss — see
                # step 3 below.
                refused_candidates = False
                if pit_row is None and bat_row is None and full_name:
                    norm_last = _normalize_player_name(
                        entry.get("last_name"),
                    )
                    open_candidates = [
                        c for c in bio_index.get(norm_last, [])
                        if c.get("bdl_id") is None
                    ]
                    scored = [
                        (_score_bdl_candidate(entry, c), c)
                        for c in open_candidates
                    ]
                    scored.sort(key=lambda x: x[0], reverse=True)
                    top_score = scored[0][0] if scored else 0
                    runner_up = scored[1][0] if len(scored) > 1 else 0
                    if top_score >= 70 and top_score > runner_up:
                        winner = scored[0][1]
                        winner_pid = winner["player_id"]
                        # Stamp the matched side. Then mirror to
                        # the OTHER bio table if a row exists for
                        # the same player_id with no bdl_id (two-
                        # way players like Ohtani: same bdl_id
                        # belongs on both rows).
                        if winner["_side"] == "pitcher":
                            cand_pit = (
                                db.query(_Pitcher)
                                .filter(_Pitcher.player_id == winner_pid)
                                .first()
                            )
                            if cand_pit is not None and cand_pit.bdl_id is None:
                                cand_pit.bdl_id = bdl_player_id
                                counts["bdl_id:stamped"] += 1
                                pit_row = cand_pit
                                # Keep the in-memory index honest so
                                # a later BDL roster entry can't
                                # re-target the same row.
                                winner["bdl_id"] = bdl_player_id
                            mirror_bat = (
                                db.query(_Player)
                                .filter(_Player.player_id == winner_pid)
                                .first()
                            )
                            if mirror_bat is not None and mirror_bat.bdl_id is None:
                                mirror_bat.bdl_id = bdl_player_id
                                bat_row = mirror_bat
                        else:
                            cand_bat = (
                                db.query(_Player)
                                .filter(_Player.player_id == winner_pid)
                                .first()
                            )
                            if cand_bat is not None and cand_bat.bdl_id is None:
                                cand_bat.bdl_id = bdl_player_id
                                counts["bdl_id:stamped"] += 1
                                bat_row = cand_bat
                                winner["bdl_id"] = bdl_player_id
                            mirror_pit = (
                                db.query(_Pitcher)
                                .filter(_Pitcher.player_id == winner_pid)
                                .first()
                            )
                            if mirror_pit is not None and mirror_pit.bdl_id is None:
                                mirror_pit.bdl_id = bdl_player_id
                                pit_row = mirror_pit
                    else:
                        # ⚠️ THE RUBRIC LOOKED AND SAID NO. It used to fall
                        # through to creation by name search, on the argument
                        # that "a brand-new player BDL just started shipping
                        # is the more likely explanation than a name-twin
                        # collision we're guessing at". This class is exactly
                        # where that argument fails: a candidate SCORED and
                        # was refused means a same-named row already exists,
                        # which is the definition of a possible collision —
                        # and the fallback matches on name alone, with no DOB
                        # check, so it is least able to tell them apart
                        # precisely when the risk is highest.
                        #
                        # Refused-a-candidate and found-nothing are different
                        # answers and now take different paths. A genuinely
                        # new player has no candidate at all, so he still
                        # reaches creation below; a name-twin does not.
                        refused_candidates = bool(scored)

                # 3. Still no match — a genuinely new BDL player with no MLBAM
                #    id in our tables. ⚠️ NO LOOKUP HERE ANY MORE. This used to
                #    ask the MLB Stats API's /people/search for the id; that
                #    API is not used anywhere in this app. The player waits in
                #    `unresolved` until the Chadwick matcher
                #    (scripts/chadwick_catchup.py) maps him, and his stats are
                #    skipped by the nightly until then.
                if pit_row is None and bat_row is None and refused_candidates:
                    # Declined by the rubric AND not created. Surfaced rather
                    # than dropped: this is the shape a name-twin collision
                    # takes, and it wants an operator, not a guess.
                    counts["refused_name_twin"] += 1
                    unresolved.append({
                        "bdl_id":    bdl_player_id,
                        "full_name": full_name,
                        "team":      lahman_code,
                        "reason":    "rubric refused a same-named candidate; "
                                     "not created, to avoid a name-twin collision",
                    })
                elif pit_row is None and bat_row is None:
                    counts["awaiting_mapping"] += 1
                    unresolved.append({
                        "bdl_id":    bdl_player_id,
                        "full_name": full_name,
                        "team":      lahman_code,
                        "reason":    "no MLBAM id yet; awaiting the Chadwick mapping",
                    })
                    continue

                # 4. Clear stale mlb_last_season — the player is on
                #    an active roster, so any retired-year stamp
                #    Lahman left behind is wrong.
                if pit_row is not None and pit_row.mlb_last_season is not None:
                    pit_row.mlb_last_season = None
                    counts["pitchers_bio:reactivated"] += 1
                if bat_row is not None and bat_row.mlb_last_season is not None:
                    bat_row.mlb_last_season = None
                    counts["players_bio:reactivated"] += 1

                # 5. Apply team to the current-year season rows.
                resolved_player_id = (
                    (pit_row.player_id if pit_row else None)
                    or (bat_row.player_id if bat_row else None)
                )
                if resolved_player_id is not None:
                    actions = _apply_team_to_season_rows(
                        db,
                        player_id=resolved_player_id,
                        year=current_year,
                        abbr=lahman_code,
                        create_pitcher=pit_row is not None,
                        create_batter=bat_row  is not None,
                    )
                    for a in actions:
                        counts[a] = counts.get(a, 0) + 1

            # Rate-limit between team calls (1 BDL request per
            # team, 30 teams → ~30 calls. Under-budget for the
            # 5/sec ceiling with `_BDL_RATE_LIMIT_SLEEP` spacing.)
            time.sleep(_BDL_RATE_LIMIT_SLEEP)

        db.commit()

    # Post-loop: same-season stats backfill for each newly-created
    # bio. `backfill_player_seasons` opens its own session and uses
    # the MLB Stats API, so we have to call it AFTER the outer
    # commit above. Failures are logged and counted but don't roll
    # back the bio insert — better to have the bio without stats
    # than no bio at all.
    backfill_results: list[dict] = []
    for _, new_pid in new_discoveries:
        try:
            r = backfill_player_seasons(new_pid, current_year, current_year)
            backfill_results.append({"player_id": new_pid, **r})
        except Exception as exc:
            log.warning(
                "discover: backfill_player_seasons(%d) FAILED: %s",
                new_pid, exc,
            )
            backfill_results.append({
                "player_id": new_pid,
                "status":    f"backfill_failed: {exc}",
            })

    total = sum(counts.values())
    return {
        "status":            "ok",
        "total":             total,
        "counts":            counts,
        "failed_teams":      failed_teams,
        # Players BDL knows about that we couldn't insert because
        # the MLB Stats API name search didn't pin a unique MLBAM
        # match. Hand-mapping (`/admin/set-bdl-id`) is the
        # workaround — rare, mostly minor-league call-ups with
        # name collisions against retired veterans.
        "unresolved":        unresolved,
        "bio_failed":        bio_failed,
        # Same-season backfill outcomes for each newly-discovered
        # MLBAM id. One entry per new bio; carries the underlying
        # `backfill_player_seasons` response (or `backfill_failed`
        # when the helper itself blew up).
        "backfill_results":  backfill_results,
    }


def discover_new_players(current_year: int) -> dict:
    """Thin wrapper that runs the full active-roster walk and
    surfaces just the discovery-related counts. Intended for an
    on-demand call after a known call-up (rookie debut, mid-season
    trade in from an unaffiliated league) so the operator doesn't
    have to wait for the next nightly.

    Delegates to `sync_all_player_teams_from_rosters` since the
    discover path is now embedded there — same roster walk, same
    BDL rate limit budget. Returns the full response from that
    helper so the caller can also see the team-sync metrics if
    they're interested.
    """
    return sync_all_player_teams_from_rosters(current_year)


def sync_player_active_status_from_bdl(current_year: int) -> dict:
    """Reconcile each player/pitcher bio row's retired/active state
    against BDL. Walks every `player_id` with a `bdl_id`, batch-
    fetches their BDL profile via `/players?player_ids[]=...`,
    AND prefetches the full active-roster firehose
    (`/players/active`) plus the injury list (`/player_injuries`),
    then applies two-way edits to `mlb_last_season`:

    Three-source "known active" check. A player counts as active
    if ANY of:
      1. Their bdl_id is in `/players/active`'s response,
      2. Their bdl_id appears in `/player_injuries`,
      3. The per-profile `active` flag (or team object presence)
         from `/players?player_ids[]=...` says active.
    The per-profile fetch alone misses IL-stashed vets (BDL drops
    `active=True` for injured players even though they're still on
    a 40-man) and mid-roster transitions where the per-profile
    cache is stale; the other two sources fill those gaps.

    - BDL active + `mlb_last_season IS NOT NULL` → clear it
      **unconditionally**. No GP guard on the activation path.
      Comeback-from-multi-year-absence cases (Chris Murphy 2024-
      2025 → 2026, Pomeranz, Kershaw-style un-retirement) need
      to flip back to active the moment BDL signals it, even
      though their `batting_gamelogs` / `pitching_gamelogs` rows
      for the current season may not exist yet.
    - BDL inactive + `mlb_last_season IS NULL` → stamp it with the
      last season he has regular-season games in (`_last_season_played`),
      **gated by the dual-source GP check** described below. Never
      `current_year - 1` blindly: a player released in spring after
      sitting out the whole previous year did not play in it, and the
      blind stamp recorded a season he never had (Dany Jiménez, Joely
      Rodríguez, José Rodríguez, Chad Smith all read 2025). With no
      season rows at all, the field is left as it was.

    The guard is direction-asymmetric on purpose: false positives
    for retirement (wrongly marking an active player retired) are
    a worse failure mode than briefly delaying retirement of an
    actually-retired player. False positives for activation are
    cheap (a retired player accidentally flipped to active just
    means a `mlb_last_season` stamp gets re-applied next pass).

    BDL also ships the player's current team object. When BDL is
    active and the team resolves to a Lahman code, the per-season
    `team` column on the current-year row is updated in the same
    pass (same path `sync_all_player_teams_from_rosters` takes from
    the roster-walk side). Inactive players' team rows aren't
    touched — leaving stale offseason DFA / minor-league assignment
    teams in place is safer than a destructive nil.

    Complements (doesn't replace) `sync_all_player_teams_from_rosters`:
    that one walks 30 BDL active-roster endpoints (one per team and
    misses players who left the league entirely between snapshots).
    This one queries by player id, so it catches retirements and
    comebacks the roster walk can't see by definition.

    Batched: chunks BDL ids into groups of 50 and paginates each
    chunk via `meta.next_cursor`. Roughly `N / 50` BDL requests for
    `N` mapped players, well within the 5/sec ceiling.

    Dual-source GP guard on the **retirement path only** (does NOT
    apply to activation — see the asymmetry note above). BDL flips
    `active` to false the moment a player is DFA'd or optioned to
    AAA, but their season stats still carry the GP they accumulated
    before the move. Stamping `mlb_last_season` on those players
    would mark live rostered-elsewhere vets as retired. Before any
    stamp, we apply two checks:

    1. Batch-fetch `/season_stats` for the candidate set and require
       the side-appropriate `gp` field (`batting_gp` for batters,
       `pitching_gp` for pitchers) to be zero or null.
    2. Cross-check our own `batting_gamelogs` / `pitching_gamelogs`
       table for any row in the current season. BDL has been
       observed to under-report `batting_gp` for some active
       players (Vlad Jr. bdl_id=1410), so our nightly-ingested
       gamelogs are the tie-breaker.

    Both must show zero before the stamp lands. Any survivor is
    counted under `skipped_due_to_gp` regardless of which source
    rescued them.

    Returns a `counts` dict with `total_checked / activated / retired
    / skipped_due_to_gp / injured_protected / team_updated / no_data
    / failed`. `no_data` is the count of targets BDL didn't return a
    profile for (stale bdl_id BDL has since removed); treat as
    inconclusive — the DB stays as-is. `injured_protected` is the
    count of would-be retirement candidates where the injury list
    was the ONLY source that saved them (per-profile + active-roster
    both said inactive); useful for verifying the injury source is
    pulling its weight.
    """
    _get_bdl_key()

    from database.models import BattingGameLog as _BattingGameLog
    from database.models import Pitcher as _Pitcher
    from database.models import PitchingGameLog as _PitchingGameLog
    from database.models import Player as _Player

    counts: dict[str, int] = {
        "total_checked":      0,
        "activated":          0,   # mlb_last_season cleared
        "retired":            0,   # mlb_last_season stamped
        "skipped_due_to_gp":  0,   # BDL says inactive but season GP > 0
        "retire_skipped_no_seasons": 0,   # inactive, but no season rows to stamp from
        "injured_protected":  0,   # would-be retirement, saved by injury list
        "team_updated":       0,   # current-year season row's team changed
        "no_data":            0,   # BDL didn't return a profile for this id
        "failed":             0,   # request blew up for this id's batch
    }

    # Three-source "known active" signal. The per-player `/players`
    # fetch alone misses two real-world states where a player IS in
    # MLB but BDL's per-profile `active` flag goes false:
    #   • IL stash — BDL drops `active=True` for injured players,
    #     even though they're still on a 40-man and rehabbing.
    #   • Brief mid-roster transitions — DFA-then-reinstate the same
    #     day can leave the per-profile cache stale for hours.
    # Both `/players/active` (the active-roster firehose) and
    # `/player_injuries` (the injury list) catch these. Either
    # presence is enough to flip a player into the "known active"
    # bucket below. Both paginate via `meta.next_cursor`; failures
    # log and degrade silently so a flaky BDL endpoint can't block
    # the rest of the sync.
    # A list that failed part-way is INCOMPLETE: a player missing from it may
    # simply be on the page that didn't arrive. Retirement is then skipped for
    # the whole night (activation still runs — it only needs a positive signal).
    lists_complete = {"ok": True}

    def _paginate_ids(path: str, id_picker) -> set[int]:
        out: set[int] = set()
        cursor: Optional[str] = None
        while True:
            params: dict = {"per_page": 100}
            if cursor:
                params["cursor"] = cursor
            try:
                data = _bdl_get_json(path, params)
            except Exception as exc:
                log.warning(
                    "sync_active_status: %s page failed: %s — no retirements tonight", path, exc,
                )
                lists_complete["ok"] = False
                break
            for entry in (data.get("data") or []):
                pid = id_picker(entry)
                if pid is not None:
                    try:
                        out.add(int(pid))
                    except (TypeError, ValueError):
                        continue
            cursor = (data.get("meta") or {}).get("next_cursor")
            if not cursor:
                break
            time.sleep(_BDL_RATE_LIMIT_SLEEP)
        return out

    active_bdl_ids = _paginate_ids(
        "players/active",
        lambda e: e.get("id"),
    )
    injured_bdl_ids = _paginate_ids(
        "player_injuries",
        lambda e: (e.get("player") or {}).get("id"),
    )
    log.info(
        "sync_active_status: %d active roster players, "
        "%d injured players from BDL",
        len(active_bdl_ids), len(injured_bdl_ids),
    )

    with connection.get_session() as db:
        targets: list[tuple[str, int, int]] = []  # (side, player_id, bdl_id)
        for r in db.query(_Player).filter(_Player.bdl_id.isnot(None)).all():
            targets.append(("batter", int(r.player_id), int(r.bdl_id)))
        for r in db.query(_Pitcher).filter(_Pitcher.bdl_id.isnot(None)).all():
            targets.append(("pitcher", int(r.player_id), int(r.bdl_id)))
        counts["total_checked"] = len(targets)

        # Two-way players (Ohtani) share a bdl_id across both sides;
        # one fetch covers both. Sort for deterministic batching.
        unique_bdl_ids = sorted({t[2] for t in targets})
        by_bdl_id: dict[int, dict] = {}
        batch_size = 50
        for start in range(0, len(unique_bdl_ids), batch_size):
            chunk = unique_bdl_ids[start:start + batch_size]
            cursor: Optional[str] = None
            while True:
                params: dict = {
                    "player_ids[]": chunk,
                    "per_page":     100,
                }
                if cursor:
                    params["cursor"] = cursor
                try:
                    data = _bdl_get_json("players", params)
                except Exception as exc:
                    log.warning(
                        "sync_player_active_status: batch starting at "
                        "%d (size %d) failed: %s", start, len(chunk), exc,
                    )
                    counts["failed"] += len(chunk)
                    break
                for row in (data.get("data") or []):
                    pid = row.get("id")
                    if pid is None:
                        continue
                    by_bdl_id[int(pid)] = row
                cursor = (data.get("meta") or {}).get("next_cursor")
                if not cursor:
                    break
            time.sleep(_BDL_RATE_LIMIT_SLEEP)

        # Defer the retired-stamp decision into a candidate list.
        # BDL's `active` flag goes false the moment a player is DFA'd
        # or sent to AAA, but they may already have current-season GP
        # — stamping `mlb_last_season` on them would mark live players
        # as retired. We resolve below via a season-stats batch fetch
        # gated on the side-appropriate `gp` field.
        retirement_candidates: list[tuple[str, int, int, object]] = []
        for side, player_id, bdl_id in targets:
            p = by_bdl_id.get(bdl_id)
            if p is None:
                counts["no_data"] += 1
                continue
            # BDL ships an explicit `active` bool on recent responses.
            # When missing (older payload shape), use team presence
            # as a proxy. This is the PER-PROFILE signal; the two
            # roster sources below are the additional safety nets.
            active_field = p.get("active")
            if isinstance(active_field, bool):
                bdl_active = active_field
            else:
                bdl_active = (p.get("team") or {}).get("id") is not None

            on_active_roster = bdl_id in active_bdl_ids
            on_injured_list  = bdl_id in injured_bdl_ids
            # "Known active" = present in any of the three sources.
            # Per-profile alone misses IL-stashed vets (BDL drops
            # `active=True` for them) and mid-roster transitions
            # where the cache is stale.
            known_active = on_active_roster or on_injured_list or bdl_active

            row = (
                db.get(_Player,  player_id) if side == "batter"
                else db.get(_Pitcher, player_id)
            )
            if row is None:
                continue

            if known_active and row.mlb_last_season is not None:
                # Activation is UNCONDITIONAL — no GP guard. Three
                # sources agree-or-any-one-says-active flips a
                # retired-in-DB player back to active. Lets multi-
                # year-absence returners (Chris Murphy 2024-2025
                # → 2026) flip back on their first ingest, even
                # before their current-season gamelog rows land.
                # The GP guard below applies ONLY in the retirement
                # direction; do not extend it here.
                row.mlb_last_season = None
                counts["activated"] += 1
            elif (
                not on_active_roster
                and not on_injured_list
                and not bdl_active
                and row.mlb_last_season is None
            ):
                # All three sources say inactive AND the DB has the
                # player as currently active. Defer to the GP-guarded
                # retirement check below.
                retirement_candidates.append((side, player_id, bdl_id, row))
            elif (
                on_injured_list
                and not on_active_roster
                and not bdl_active
                and row.mlb_last_season is None
            ):
                # Injured-list-only save: the per-profile flag AND
                # the active-roster firehose both said inactive;
                # only the injury list rescued this player from
                # retirement candidacy. Track it so the operator
                # can verify the injury source is doing useful work.
                counts["injured_protected"] += 1

            # Sync current team only when the per-profile fetch
            # actually carries a team object. The active-roster /
            # injured signals confirm "still in MLB" but don't
            # ship a team column to write through.
            if bdl_active:
                team_bdl_id = (p.get("team") or {}).get("id")
                team_code = (
                    _BDL_TO_LAHMAN_TEAM_MAP.get(team_bdl_id)
                    if team_bdl_id else None
                )
                if team_code:
                    actions = _apply_team_to_season_rows(
                        db,
                        player_id=player_id,
                        year=current_year,
                        abbr=team_code,
                        create_pitcher=(side == "pitcher"),
                        create_batter=(side == "batter"),
                    )
                    if any("updated" in a or "created" in a for a in actions):
                        counts["team_updated"] += 1

        # GP guard: batch-fetch season_stats for every candidate's
        # bdl_id. If the side-appropriate `gp` field is > 0, the
        # player has played this season — don't stamp them retired
        # regardless of what BDL's `active` flag says. Pitchers
        # check `pitching_gp`; batters check `batting_gp`; two-way
        # players (Ohtani) get one fetch per bdl_id and each side
        # checks the field that's relevant to its bio table.
        # The "has he played?" season is the one users see (display_season), not
        # the calendar year: from Jan 1 until the new season's first games, nobody
        # has a game in the new year, and the calendar year stripped every free
        # agent of his protection and stamped him retired.
        guard_season = display_season()
        if retirement_candidates and not lists_complete["ok"]:
            counts["retire_skipped_incomplete_lists"] = len(retirement_candidates)
            retirement_candidates = []
        if retirement_candidates:
            candidate_bdl_ids = list({c[2] for c in retirement_candidates})
            gp_rows = _fetch_bdl_batch_stats(
                candidate_bdl_ids, guard_season,
            )
            for side, player_id, bdl_id, row in retirement_candidates:
                stat_row = gp_rows.get(bdl_id) or {}
                gp_field = (
                    "pitching_gp" if side == "pitcher" else "batting_gp"
                )
                bdl_gp = stat_row.get(gp_field) or 0
                if bdl_gp > 0:
                    counts["skipped_due_to_gp"] += 1
                    continue
                # Second source of truth — our own gamelog tables.
                # BDL has been observed to under-report season GP
                # for some active players (Vlad Jr. bdl_id=1410 →
                # `batting_gp = 0` despite a full season of rows).
                # Trust our nightly-ingested gamelogs as the
                # tie-breaker: any current-season row for this
                # player means they've actually played, and the
                # retirement stamp would be wrong regardless of
                # what BDL reports.
                gamelog_model = (
                    _PitchingGameLog if side == "pitcher"
                    else _BattingGameLog
                )
                our_gp = (
                    db.query(func.count(gamelog_model.game_id))
                    .filter(gamelog_model.player_id == player_id,
                            gamelog_model.season   == guard_season)
                    .scalar()
                ) or 0
                if our_gp > 0:
                    counts["skipped_due_to_gp"] += 1
                    continue
                last = _last_season_played(db, player_id)
                if last is None:
                    counts["retire_skipped_no_seasons"] += 1
                    continue
                row.mlb_last_season = last
                counts["retired"] += 1

        db.commit()

    return {"status": "ok", "counts": counts}


def _last_season_played(db, player_id: int) -> Optional[int]:
    """The last season `player_id` has a regular-season row with games in,
    batting or pitching — what `mlb_last_season` means. None when he has no
    such row (the caller then leaves the field alone)."""
    years = [s.year for s in crud.get_player_seasons(db, player_id) if (s.G or 0) > 0]
    years += [s.year for s in crud.get_pitcher_seasons(db, player_id) if (s.G or 0) > 0]
    return max(years) if years else None


def repair_null_stats(current_year: int) -> dict:
    """Find every current-year season row with `last_updated IS NULL`
    — those are placeholder rows the Phase 5 roster sync created but
    that the nightly stat-fill path never landed on (the gating bug
    we just fixed). For each one, fetch the player's MLB Stats API
    splits and write them in, stamping `last_updated` so future
    nightlies treat the row as fresh.

    Idempotent — calling again after a successful run is a no-op
    because the repaired rows now have `last_updated` set.
    """
    now = datetime.datetime.utcnow()
    pit_repaired = 0
    pit_no_data  = 0
    bat_repaired = 0
    bat_no_data  = 0
    pit_no_bdl   = 0
    bat_no_bdl   = 0

    from database.models import Pitcher as _PitBio
    from database.models import Player as _PlrBio

    with connection.get_session() as db:
        # Pitcher side — bulk-fetch BDL stats for every null-row
        # pitcher in one batched call (or several, paginated).
        pit_rows = (
            db.query(_PitcherSeason)
            .filter(_PitcherSeason.year == current_year,
                    _PitcherSeason.last_updated.is_(None))
            .all()
        )
        # Map pid → bdl_id, dropping any without a mapping.
        pit_pid_to_bdl: dict[int, int] = {}
        for r in pit_rows:
            bio = db.get(_PitBio, r.player_id)
            if bio is None or bio.bdl_id is None:
                pit_no_bdl += 1
                continue
            pit_pid_to_bdl[r.player_id] = int(bio.bdl_id)
        raw_pit = _fetch_bdl_batch_stats(
            list(pit_pid_to_bdl.values()), current_year,
        ) if pit_pid_to_bdl else {}
        # Reverse-map bdl_id → parsed pitcher stats.
        pit_stats_by_pid: dict[int, dict] = {}
        for pid, bdl_id in pit_pid_to_bdl.items():
            row = raw_pit.get(bdl_id)
            if row is None:
                continue
            pit_stats_by_pid[pid] = _parse_bdl_pitcher_row(row)

        for r in pit_rows:
            if r.player_id not in pit_pid_to_bdl:
                continue
            stats = pit_stats_by_pid.get(r.player_id)
            if stats is None:
                pit_no_data += 1
                continue
            for key in ("G", "GS", "W", "L", "SV", "IP",
                        "H", "ER", "HR", "BB", "SO",
                        "ERA", "WHIP", "K_per9"):
                value = stats.get(key)
                if value is not None:
                    setattr(r, key, value)
            # Derive BB/9 + HR/9 from the merged components since
            # BDL only ships K/9. FIP is filled by the nightly's
            # entry-build path; not re-derived here to keep this
            # repair endpoint scoped to overlay refresh.
            ip = stats.get("IP") or 0.0
            if ip:
                r.BB_per9 = round((stats.get("BB") or 0) * 9 / ip, 2)
                r.HR_per9 = round((stats.get("HR") or 0) * 9 / ip, 2)
            r.last_updated = now
            pit_repaired += 1

        # Batter side — same shape.
        bat_rows = (
            db.query(_PlayerSeason)
            .filter(_PlayerSeason.year == current_year,
                    _PlayerSeason.last_updated.is_(None))
            .all()
        )
        bat_pid_to_bdl: dict[int, int] = {}
        for r in bat_rows:
            bio = db.get(_PlrBio, r.player_id)
            if bio is None or bio.bdl_id is None:
                bat_no_bdl += 1
                continue
            bat_pid_to_bdl[r.player_id] = int(bio.bdl_id)
        raw_bat = _fetch_bdl_batch_stats(
            list(bat_pid_to_bdl.values()), current_year,
        ) if bat_pid_to_bdl else {}
        bat_stats_by_pid: dict[int, dict] = {}
        for pid, bdl_id in bat_pid_to_bdl.items():
            row = raw_bat.get(bdl_id)
            if row is None:
                continue
            bat_stats_by_pid[pid] = _parse_bdl_batter_row(row)

        for r in bat_rows:
            if r.player_id not in bat_pid_to_bdl:
                continue
            stats = bat_stats_by_pid.get(r.player_id)
            if stats is None:
                bat_no_data += 1
                continue
            for key in ("G", "AB", "R", "H", "doubles", "triples", "HR",
                        "RBI", "BB", "SO", "SB", "TB",
                        "BA", "OBP", "SLG", "OPS"):
                value = stats.get(key)
                if value is not None:
                    setattr(r, key, value)
            r.last_updated = now
            bat_repaired += 1

        db.commit()

    return {
        "status":           "ok",
        "year":             current_year,
        "pitcher_repaired": pit_repaired,
        "pitcher_no_data":  pit_no_data,
        "pitcher_no_bdl":   pit_no_bdl,
        "batter_repaired":  bat_repaired,
        "batter_no_data":   bat_no_data,
        "batter_no_bdl":    bat_no_bdl,
    }


def repair_ip_decimals(current_year: int) -> dict:
    """One-shot fix for `pitcher_seasons` AND `pitching_gamelogs`
    rows whose `IP` is stored as baseball notation (10.2 meaning
    10⅔ innings) rather than true decimal (10.667). Caused by
    both the legacy bref-path bug and the BDL parser's
    `float(ip)` cast (since fixed) — but existing rows persist
    the corrupted value until corrected here.

    Detection: a baseball-notation IP has tenths digit ∈ {1, 2}
    after rounding (.1 = ⅓, .2 = ⅔). True-decimal IPs round to
    tenths {0, 3, 7} (.0 / .333 / .667). The .0 case is ambiguous
    (same value in both encodings) and left alone — converting it
    would be a no-op.

    Conversion mirrors `_ip_to_decimal`: split whole + tenths,
    treat tenths as outs (1 or 2), add outs/3 back as the true
    fractional part.
    """
    seasons = _repair_ip_decimals_pitcher_seasons(current_year)
    gamelogs = _repair_ip_decimals_pitching_gamelogs(current_year)
    return {
        "status":            "ok",
        "year":              current_year,
        "pitcher_seasons":   seasons,
        "pitching_gamelogs": gamelogs,
    }


def _repair_ip_decimals_pitcher_seasons(current_year: int) -> dict:
    """Internal: per-season pitcher row repair. Updates
    `pitcher_seasons.IP` in place and stamps `last_updated` so the
    overlay-vs-overnight gate knows the row was just touched."""
    now = datetime.datetime.utcnow()
    repaired: list[dict] = []
    examined = 0
    with connection.get_session() as db:
        rows = (
            db.query(_PitcherSeason)
            .filter(_PitcherSeason.year == current_year,
                    _PitcherSeason.IP.isnot(None))
            .all()
        )
        for r in rows:
            ip = r.IP
            if ip is None:
                continue
            examined += 1
            tenths = round(float(ip) * 10) % 10
            if tenths not in (1, 2):
                continue
            whole = int(float(ip))
            outs = tenths
            fixed = round(whole + outs / 3, 3)
            repaired.append({
                "player_id": r.player_id,
                "from":      float(ip),
                "to":        fixed,
            })
            r.IP = fixed
            r.last_updated = now
        if repaired:
            db.commit()
    return {
        "examined":      examined,
        "rows_repaired": len(repaired),
        # First 10 examples so a curl can confirm the conversion
        # is doing the right thing without dumping every row.
        "examples":      repaired[:10],
    }


def _repair_ip_decimals_pitching_gamelogs(current_year: int) -> dict:
    """Internal: per-game pitching gamelog row repair. Mirrors the
    pitcher_seasons repair — same tenths-digit heuristic, same
    conversion arithmetic. The gamelog table doesn't carry a
    `last_updated` column so the only mutation is to `IP` itself.
    Scoped by `season` (the gamelog's per-row year column)."""
    from database.models import PitchingGameLog as _PitchingGameLog
    repaired: list[dict] = []
    examined = 0
    with connection.get_session() as db:
        rows = (
            db.query(_PitchingGameLog)
            .filter(_PitchingGameLog.season == current_year,
                    _PitchingGameLog.IP.isnot(None))
            .all()
        )
        for r in rows:
            ip = r.IP
            if ip is None:
                continue
            examined += 1
            tenths = round(float(ip) * 10) % 10
            if tenths not in (1, 2):
                continue
            whole = int(float(ip))
            outs = tenths
            fixed = round(whole + outs / 3, 3)
            repaired.append({
                "player_id": r.player_id,
                "game_id":   r.game_id,
                "from":      float(ip),
                "to":        fixed,
            })
            r.IP = fixed
        if repaired:
            db.commit()
    return {
        "examined":      examined,
        "rows_repaired": len(repaired),
        "examples":      repaired[:10],
    }


def backfill_player_seasons(player_id: int, year_from: int, year_to: int) -> dict:
    """Targeted historical backfill — pulls season splits from the
    MLB Stats API for each year in [year_from, year_to] and writes
    a `player_seasons` / `pitcher_seasons` row per year.

    Motivating case: Riley Greene (682985) debuted 2022 but his
    `players` row has `bbref_id=null`, so the Lahman bridge never
    attached his 2022–2025 batting rows. This endpoint backfills
    them without needing the bref_id mapping.

    Also bootstraps a missing bio (same shape as
    `sync_player_current_team`'s discovery branch) when the
    player_id resolves to a real MLB person but has no row in
    `players` / `pitchers` yet — covers IL-listed rookies like
    Domingo Gonzalez (682445) who don't show on any active roster.

    The MLB Stats API season block has `team`, so each year's row
    gets stamped with the Lahman team code for that year. WAR and the
    WAR-derived columns are never written here: they are stored values,
    no longer fetched (the upsert is column-additive, so a stored WAR
    stays as it is).

    Also opportunistically backfills `bbref_id` on the bio row via
    the Chadwick bridge — without it, the Lahman loader can never
    link this player's historical rows.
    """
    if not connection.db_available():
        return {"status": "no_db"}

    counts: dict[str, int] = {
        "player_seasons:written":      0,
        "pitcher_seasons:written":     0,
        "pitchers_bio:created":        0,
        "players_bio:created":         0,
        "bbref_id:populated":          0,
    }
    missing_years: list[int] = []

    with connection.get_session() as db:
        existing_pit = crud.get_pitcher(db, player_id)
        existing_bat = crud.get_player(db, player_id)
        in_pitchers = existing_pit is not None
        in_players  = existing_bat is not None
        bdl_id = (getattr(existing_pit, "bdl_id", None)
                  or getattr(existing_bat, "bdl_id", None))

        # New-bio bootstrap path was removed with the MLB Stats
        # API helpers — we can't insert without an MLBAM PK, and
        # BDL doesn't carry the MLBAM cross-reference. Skip if the
        # player isn't already in our DB.
        if not in_pitchers and not in_players:
            return {
                "status":    "player_not_in_db",
                "player_id": player_id,
                "hint":      "Add the player to `players` or `pitchers` first "
                             "(e.g. via Lahman load or hand-curated insert), "
                             "then re-run this backfill.",
            }

        # Populate bbref_id from the Chadwick bridge if missing.
        # Without it, the Lahman loader can't link historical rows
        # on the next archive drop.
        bridge = _load_chadwick_mlbam_to_bbref()
        bbref = bridge.get(player_id)
        if bbref:
            if in_pitchers:
                pit_row = crud.get_pitcher(db, player_id)
                if pit_row is not None and not pit_row.bbref_id:
                    pit_row.bbref_id = bbref
                    counts["bbref_id:populated"] += 1
            if in_players:
                bat_row = crud.get_player(db, player_id)
                if bat_row is not None and not bat_row.bbref_id:
                    bat_row.bbref_id = bbref
                    counts["bbref_id:populated"] += 1
            db.commit()

    for year in range(year_from, year_to + 1):
        wrote_any = False
        if in_players:
            entry = _build_backfill_batter_entry(bdl_id, year)
            if entry is not None:
                with connection.get_session() as db:
                    crud.save_player_seasons(db, player_id, [entry])
                counts["player_seasons:written"] += 1
                wrote_any = True
        if in_pitchers:
            entry = _build_backfill_pitcher_entry(bdl_id, year)
            if entry is not None:
                with connection.get_session() as db:
                    crud.save_pitcher_seasons(db, player_id, [entry])
                counts["pitcher_seasons:written"] += 1
                wrote_any = True
        if not wrote_any:
            missing_years.append(year)

    return {
        "status":        "ok",
        "player_id":     player_id,
        "year_from":     year_from,
        "year_to":       year_to,
        "counts":        counts,
        "missing_years": missing_years,
    }


# BDL ships season_stats rows with `team_name` (e.g., "Angels"),
# not a numeric id. Map short franchise names → Lahman codes so
# the backfill rows can stamp `team` correctly. Kept inline since
# `_BDL_TEAM_ID_MAP` only covers numeric ids and BDL doesn't
# expose the per-season team id on season_stats responses.
_BDL_TEAM_NAME_TO_LAHMAN: dict[str, str] = {
    "Diamondbacks": "ARI", "Braves":  "ATL", "Orioles": "BAL", "Red Sox":  "BOS",
    "Cubs":         "CHN", "White Sox": "CHA", "Reds":   "CIN", "Guardians": "CLE",
    "Rockies":      "COL", "Tigers":  "DET", "Astros":  "HOU", "Royals":    "KCA",
    "Angels":       "LAA", "Dodgers": "LAN", "Marlins": "MIA", "Brewers":   "MIL",
    "Twins":        "MIN", "Mets":    "NYN", "Yankees": "NYA", "Athletics": "ATH",
    "Phillies":     "PHI", "Pirates": "PIT", "Padres":  "SDN", "Giants":    "SFN",
    "Mariners":     "SEA", "Cardinals": "SLN", "Rays":   "TBA", "Rangers":   "TEX",
    "Blue Jays":    "TOR", "Nationals": "WAS",
    # Pre-rebrand aliases — historical seasons may surface these.
    "Indians":      "CLE",  # → Guardians 2022
}


def _pick_regular_season_row(rows: list[dict], stat_key: str) -> Optional[dict]:
    """From BDL `/season_stats` rows, pick the REGULAR-season row carrying
    `stat_key` (e.g. `pitching_ip` / `batting_ab`).

    BDL returns one row per (player, season_type): a completed season has BOTH a
    `regular` row (`postseason == False`) and a `postseason` row
    (`postseason == True`), in NON-guaranteed order. The old "first row with the
    stat" pick could therefore select the postseason line (e.g. Cade Smith 2024
    ships the postseason row first — 9 G / 10 IP — which would masquerade as his
    74 G / 75.1 IP regular season). So:

      • Prefer the explicit regular row (`postseason is False`).
      • NEVER fall back to a `postseason is True` row — a player who only appeared
        in the postseason that year yields None (skip the year) rather than a
        playoff line written as the season.
      • Back-compat: if the rows carry no `postseason` flag at all (older single-
        row shape), keep the legacy "first row with the stat" behavior.
    """
    candidates = _regular_season_rows([r for r in rows if r.get(stat_key) is not None])
    return candidates[0] if candidates else None


def _regular_season_rows(rows: list[dict]) -> list[dict]:
    """The regular-season rows among one player's BDL `/season_stats` rows, in
    their original order — the rule `_pick_regular_season_row` documents, and
    the one place it lives. Explicit regular rows (`postseason is False`) if
    there are any; otherwise the rows with no flag at all (the legacy single-row
    shape); never a row flagged `postseason is True`."""
    regular = [r for r in rows if r.get("postseason") is False]
    if regular:
        return regular
    # No explicit regular row. Rows that aren't explicitly postseason (flag
    # absent -> None) are the legacy single-row shape; keep them. Anything left
    # is explicitly postseason -> refuse.
    return [r for r in rows if r.get("postseason") is not True]


def _build_backfill_batter_entry(bdl_id: Optional[int], year: int) -> Optional[dict]:
    """Build a `player_seasons` row from BDL `/season_stats` for
    one historical year. Returns None when:
      • the player isn't BDL-mapped (`bdl_id is None`)
      • BDL has no batting activity for that year
      • the row is a pitcher's pitching-only line (no AB / PA / BB)

    BDL doesn't carry HBP / SF / SH / GIDP / IBB / CS on the
    season_stats endpoint — those columns stay nil for current-
    season backfill rows."""
    if bdl_id is None:
        return None
    try:
        data = _bdl_get_json("season_stats", {
            "player_ids[]": bdl_id,
            "season":       year,
            "per_page":     100,
        })
    except Exception:
        return None
    rows = data.get("data") or []
    if not rows:
        return None
    # BDL ships one row per (player, season_type); pick the REGULAR-season row
    # with batting activity (never the postseason row — see
    # `_pick_regular_season_row`). None when the year has no regular batting line
    # (e.g. a pitcher's pitching-only season, or postseason-only appearance).
    s = _pick_regular_season_row(rows, "batting_ab")
    if s is None:
        return None

    h  = _to_int(s.get("batting_h"))     or 0
    d2 = _to_int(s.get("batting_2b"))    or 0
    d3 = _to_int(s.get("batting_3b"))    or 0
    hr = _to_int(s.get("batting_hr"))    or 0
    team_code = _BDL_TEAM_NAME_TO_LAHMAN.get(s.get("team_name") or "")

    entry: dict = {
        "year":    year,
        "source":  "bdl",
        "G":       _to_int(s.get("batting_gp")),
        "AB":      _to_int(s.get("batting_ab")),
        "R":       _to_int(s.get("batting_r")),
        "H":       h or None,
        "doubles": _to_int(s.get("batting_2b")),
        "triples": _to_int(s.get("batting_3b")),
        "HR":      _to_int(s.get("batting_hr")),
        "RBI":     _to_int(s.get("batting_rbi")),
        "BB":      _to_int(s.get("batting_bb")),
        "SO":      _to_int(s.get("batting_so")),
        "SB":      _to_int(s.get("batting_sb")),
        "TB":      h + d2 + 2 * d3 + 3 * hr,
        "BA":      _safe_rate(s.get("batting_avg")),
        "OBP":     _safe_rate(s.get("batting_obp")),
        "SLG":     _safe_rate(s.get("batting_slg")),
        "OPS":     _safe_rate(s.get("batting_ops")),
    }
    if team_code:
        entry["team"] = team_code
    return entry


def _build_backfill_pitcher_entry(bdl_id: Optional[int], year: int) -> Optional[dict]:
    """Pitcher counterpart to `_build_backfill_batter_entry`. BDL
    doesn't ship per-9 rates other than K/9 on season_stats; we
    round ERA / WHIP / K/9 to 2 dp to match the nightly entry
    builder's precision. IP is stored as TRUE DECIMAL (BDL ships
    baseball notation, "75.1" = 75⅓), and FIP is computed from the
    HR/BB/SO components — both mirroring the nightly builder."""
    if bdl_id is None:
        return None
    try:
        data = _bdl_get_json("season_stats", {
            "player_ids[]": bdl_id,
            "season":       year,
            "per_page":     100,
        })
    except Exception:
        return None
    rows = data.get("data") or []
    if not rows:
        return None
    # Pick the REGULAR-season row with innings pitched, never the postseason row
    # (BDL ships both for a completed season, in non-guaranteed order — see
    # `_pick_regular_season_row`). None when the year has no regular pitching line.
    s = _pick_regular_season_row(rows, "pitching_ip")
    if s is None:
        return None
    team_code = _BDL_TEAM_NAME_TO_LAHMAN.get(s.get("team_name") or "")

    # BDL ships `pitching_ip` in baseball notation ("75.1" = 75⅓); convert to
    # TRUE DECIMAL (75.333) for storage — the DB stores decimal and the client
    # renders notation for display (`formatIP`). `_safe_rate` would persist the
    # raw notation (the bug that made 2024/2025 display "75.0"/"73.1").
    ip_dec = _ip_str_to_decimal(s.get("pitching_ip"))

    entry: dict = {
        "year":   year,
        "source": "bdl",
        "G":      _to_int(s.get("pitching_gp")),
        "GS":     _to_int(s.get("pitching_gs")),
        "W":      _to_int(s.get("pitching_w")),
        "L":      _to_int(s.get("pitching_l")),
        "SV":     _to_int(s.get("pitching_sv")),
        "IP":     ip_dec,
        "H":      _to_int(s.get("pitching_h")),
        "ER":     _to_int(s.get("pitching_er")),
        "HR":     _to_int(s.get("pitching_hr")),
        "BB":     _to_int(s.get("pitching_bb")),
        "SO":     _to_int(s.get("pitching_k")),
        "ERA":    _round_or_none(_safe_rate(s.get("pitching_era")), 2),
        "WHIP":   _round_or_none(_safe_rate(s.get("pitching_whip")), 2),
        "K_per9": _round_or_none(_safe_rate(s.get("pitching_k_per_9")), 2),
        # No FIP: the season line has no HBP, and FIP without it is wrong.
        # `recalculate_pitching_fip` sets it once the game logs supply HBP.
    }
    if team_code:
        entry["team"] = team_code
    return entry


def _to_int(v) -> Optional[int]:
    """Defensive int parse; returns None for blank / non-numeric."""
    if v is None or v == "":
        return None
    try:
        return int(v)
    except (TypeError, ValueError):
        try:
            return int(float(v))
        except (TypeError, ValueError):
            return None


def _batted(pa, ab, bb) -> bool:
    """True if a line shows any batting activity. Nulls count as 0 —
    BDL ships `plate_appearances` null on some rows that still carry AB
    (19 such 2026 rows), so PA alone cannot decide it."""
    return any((_to_int(v) or 0) > 0 for v in (pa, ab, bb))


def _ip_str_to_decimal(v) -> Optional[float]:
    """Convert IP from MLB API string ('6.1' = 6⅓) to decimal innings."""
    if v is None or v == "":
        return None
    try:
        s = str(v)
        whole, _, frac = s.partition(".")
        outs = int(frac[:1]) if frac and frac[:1].isdigit() else 0
        return round((int(whole) if whole else 0) + outs / 3, 3)
    except Exception:
        return None


# ---------------------------------------------------------------------------
# BallDontLie game-centric gamelogs
# ---------------------------------------------------------------------------
#
# The MLB Stats API path above is player-centric: one call per player
# per season. The nightly Phase 4 ran ~2,400 calls per night at that
# shape. BDL's `/stats?game_id={id}` gives us every player's line for
# one game in a single call, so the same coverage drops to ~15 calls
# per day (one per game).
#
# Discovery / mapping notes:
#   • BDL ships its own player ids — we reverse-lookup our MLBAM PK
#     via `players.bdl_id` / `pitchers.bdl_id` before insert. Stat
#     rows whose bdl_id isn't in our DB are skipped (typical for
#     minor-league callups that BDL knows about but our mapping
#     bootstrap hasn't reached yet — the next bootstrap pass will
#     catch them).
#   • Each player gets up to two rows per game in BDL's response —
#     one batting (ip is null) and one pitching (ip is not null).
#     Two-way players (Ohtani) get one of each, both keyed to the
#     same bdl_id; the parser routes them to the right table.

def fetch_bdl_games_for_date(date_str: str,
                             finals_only: bool = True) -> list[dict]:
    """Return BDL games for one local-date (`yyyy-MM-dd`). Filters
    to **regular-season** games (`season_type == "regular"`) and,
    by default, to finals (`STATUS_FINAL`).

    The regular-season filter is what keeps spring training,
    postseason, and the All-Star exhibition out of the gamelog
    tables — BDL serves all of these from the same `/games`
    endpoint, but only regular-season rows are meaningful for
    our `player_seasons` / gamelog schemas (which assume one
    season's worth of rows per player-year).

    The finals filter avoids writing incomplete lines for games
    still in progress. Pass `finals_only=False` to include all
    statuses for debugging.
    """
    try:
        data = _bdl_get_json("games", {
            "dates[]":  date_str,
            "per_page": 100,
        })
    except Exception as exc:
        # Previously this silently returned [] — that masked any
        # rate-limit / auth / network failure as "0 games today",
        # which is indistinguishable from a quiet date. Log the
        # full traceback so Railway shows what blew up.
        log.exception(
            "fetch_bdl_games_for_date(%s): /games request failed: %s",
            date_str, exc,
        )
        # Raised, not []: an empty list read as "0 games that day" — the date's status came out
        # "ok" and the failure vanished from every summary (the pre-release audit, 2026-12-01).
        # The nightly's per-date loop and the backfill script both catch it per date.
        raise
    all_games = data.get("data") or []
    regular_season = [
        g for g in all_games if g.get("season_type") == "regular"
    ]
    if finals_only:
        games = [g for g in regular_season if g.get("status") == "STATUS_FINAL"]
    else:
        games = regular_season
    log.info(
        "fetch_bdl_games_for_date(%s): %d games returned, "
        "%d regular-season, %d after status filter",
        date_str, len(all_games), len(regular_season), len(games),
    )
    return games


def _bdl_id_owners(db, bdl_id: int) -> set[int]:
    """Our player_ids whose bio row (either table) carries `bdl_id`."""
    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player
    out: set[int] = set()
    for model in (_Player, _Pitcher):
        out.update(int(r[0]) for r in db.query(model.player_id).filter(model.bdl_id == bdl_id).all())
    return out


def _shared_bdl_ids(db) -> set[int]:
    """bdl_ids carried by MORE THAN ONE of our player_ids.

    ⚠️ A balldontlie id is one man. Every stats writer goes per player (our id ->
    its bdl_id -> balldontlie's line), so an id on two of our rows writes the same
    line onto both — that is how a retired José Ramírez came to hold sixty of the
    Guardians' José Ramírez's games. A two-way player carries his id on both bio
    tables under ONE player_id; that is not sharing."""
    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player
    owners: dict[int, set[int]] = {}
    for model in (_Player, _Pitcher):
        for pid, bdl in db.query(model.player_id, model.bdl_id).filter(model.bdl_id.isnot(None)).all():
            owners.setdefault(int(bdl), set()).add(int(pid))
    return {b for b, pids in owners.items() if len(pids) > 1}


def _without_shared_bdl_ids(id_map: dict, shared: set[int], label: str = "") -> dict:
    """`{player_id: bdl_id}` with every shared bdl_id dropped (and logged). The
    writers then leave both rows alone until an operator says which man it is,
    rather than writing the same line onto two people."""
    dropped = sorted(pid for pid, b in id_map.items() if b is not None and int(b) in shared)
    if dropped:
        log.warning("%sskipping %d player(s) whose bdl_id is shared with another of our ids: %s",
                    f"[{label}] " if label else "", len(dropped), dropped)
    return {pid: b for pid, b in id_map.items() if not (b is not None and int(b) in shared)}


_BDL_ALIASES_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                 "data", "bdl_id_aliases.json")


def _bdl_aliases() -> dict[int, int]:
    """{alias_bdl_id: bdl_id} from data/bdl_id_aliases.json — a second balldontlie
    record of a player we already map (Seth Halvorsen: 1015 -> 5868766)."""
    try:
        with open(_BDL_ALIASES_PATH) as f:
            return {int(a["alias_bdl_id"]): int(a["bdl_id"]) for a in json.load(f).get("aliases", [])}
    except FileNotFoundError:
        return {}


def _gamelog_bdl_map(db) -> dict[int, int]:
    """_bdl_to_mlbam_map plus the aliases, for reading GAME LINES only: an
    alias's line lands on the player its id is an alias of. fetch_bdl_game_stats
    then keeps one line per player per game. An alias that is itself mapped to
    someone, or whose target isn't mapped, is ignored."""
    m = _bdl_to_mlbam_map(db)
    for alias, target in _bdl_aliases().items():
        if alias not in m and target in m:
            m[alias] = m[target]
    return m


def _fold_name(s) -> str:
    import unicodedata as _ud
    return "".join(ch for ch in _ud.normalize("NFKD", s or "") if not _ud.combining(ch)).lower().strip()


_SURNAME_SUFFIXES = {"jr.", "jr", "sr.", "sr", "ii", "iii", "iv"}


def _surname_key(name) -> str:
    """The last word of a surname, folded, with a Jr./Sr./II-IV suffix dropped:
    "Wade Jr." -> "wade", "Kiner-Falefa" -> "kiner-falefa"."""
    words = [w for w in _fold_name(name).replace(",", " ").split() if w not in _SURNAME_SUFFIXES]
    return words[-1] if words else ""


def _no_detail(stat: dict) -> bool:
    """A /stats line balldontlie shipped without its detailed box score."""
    return all(stat.get(k) is None for k in ("plate_appearances", "doubles", "stolen_bases"))


_BASES = {"second": 2, "2nd": 2, "third": 3, "3rd": 3, "home": 4}


def _steal_events(plays: list[dict]) -> dict:
    """{folded last name: set of steal events} from balldontlie's play-by-play.

    ⚠️ COLLAPSED BY PLAY IDENTITY, NOT BY TEXT. A standalone steal arrives twice
    — a "Stolen Base" / "Caught Stealing" row and a "Play Result" echo with the
    same text — while a steal inside another play ("Kwan stole second" in a
    strikeout's result) arrives once, as the Play Result. Rows carry no play id,
    and `outs` differs between an event and its echo (Abrams 2026-04-14: 0 on
    the pickoff row, 3 on the strikeout that holds it). So every row is read,
    and an event is (inning, half, runner, SB or CS, base): the echo collapses
    onto its event, and two separate steals by one runner — second then third,
    or in two innings — stay two. (One runner stealing the SAME base twice in
    one half-inning would need the order to bat around; it would read as one.)
    An OVERTURNED call marks its runners unreadable (`None`) rather than
    guessing what stood; an upheld challenge stands (its echo row just carries
    the note, and collapses onto the event like any other echo)."""
    import re as _re
    events: dict = {}
    pat = _re.compile(r"([a-z][a-z.'\- ]*?) (stole|steals \(\d+\)|(?:picked off and )?caught stealing) "
                      r"(second|third|home|2nd|3rd)")
    for p in plays:
        t = _fold_name(p.get("text"))
        if not t:
            continue
        reviewed = "overturned" in t
        for m in pat.finditer(t):
            runner = _surname_key(m.group(1).split(",")[-1])
            if reviewed:
                events[runner] = None
                continue
            if events.get(runner, set()) is None:
                continue
            kind = "CS" if "caught" in m.group(2) else "SB"
            events.setdefault(runner, set()).add(
                (p.get("inning"), p.get("inning_type"), kind, _BASES[m.group(3)]))
    return events


_STEAL_PLAY_TYPES = {"stolen base", "caught stealing", "pickoff caught stealing"}


def _name_tokens(s) -> set:
    """Folded word tokens, hyphenated names split: "Kiner-Falefa" -> kiner, falefa."""
    import re as _re
    return set(_re.findall(r"[a-z0-9']+", _fold_name(s).replace("-", " ")))


def _steal_play_tokens(plays: list[dict]) -> set:
    """Every word in any play that could hold a steal or a caught stealing: one
    typed as such, or whose text says "stole" / "steal". Deliberately loose —
    the whole text, not just the runner the pattern reads, overturned calls
    included — because it only ever withholds a 0."""
    toks: set = set()
    for p in plays:
        t = _fold_name(p.get("text"))
        if _fold_name(p.get("type")) in _STEAL_PLAY_TYPES or "stole" in t or "steal" in t:
            toks |= _name_tokens(t)
    return toks


def _surname_tokens(name) -> set:
    """A surname's tokens, accents folded and Jr./Sr./II-IV set aside, every word
    of a multi-word surname kept: "De La Cruz" -> de, la, cruz."""
    return {w for w in _name_tokens(name) if w not in _SURNAME_SUFFIXES}


def _plays_complete(plays: list[dict], game: dict) -> bool:
    """The feed is provably whole: its highest scores equal the game's final
    score, and every half-inning the game had is present (the home half of the
    last inning only if the home team batted in it)."""
    away, home = (game.get("away_team_data") or {}), (game.get("home_team_data") or {})
    if not plays or away.get("runs") is None or home.get("runs") is None:
        return False
    if max(p.get("away_score") or 0 for p in plays) != away["runs"] or \
            max(p.get("home_score") or 0 for p in plays) != home["runs"]:
        return False
    halves = {(p.get("inning"), p.get("inning_type")) for p in plays}
    a_inn, h_inn = away.get("inning_scores") or [], home.get("inning_scores") or []
    for i in range(1, len(a_inn) + 1):
        if (i, "Top") not in halves:
            return False
        if i <= len(h_inn) and h_inn[i - 1] not in (None, "X", "x") and (i, "Bottom") not in halves:
            return False
    return bool(a_inn)


def _fetch_bdl_plays(game_id: int) -> list[dict]:
    """Every play of a game, in order (raises if balldontlie can't be read)."""
    plays: list[dict] = []
    cursor = None
    while True:
        params: dict = {"game_id": game_id, "per_page": 100}   # /plays filters on the singular
        if cursor is not None:
            params["cursor"] = cursor
        page = _bdl_get_json("plays", params)
        plays.extend(page.get("data") or [])
        cursor = (page.get("meta") or {}).get("next_cursor")
        if cursor is None:
            return plays


def _pitchers_named_in_plays(plays: list[dict]) -> set:
    """Folded last names the plays name as pitching: either side of "A relieved
    B", and A in "A pitches to B". A name says nothing on its own about WHICH
    player — the caller applies the exactly-one-player rule."""
    import re as _re
    named: set = set()
    for p in plays:
        t = (p.get("text") or "").strip().rstrip(".")
        m = _re.match(r"(.+?) relieved (.+)$", t)
        if m:
            named |= {_surname_key(m.group(1)), _surname_key(m.group(2))}
        m = _re.match(r"(.+?) pitches to ", t)
        if m:
            named.add(_surname_key(m.group(1)))
    named.discard("")
    return named


def _admit_named_pitchers(game_id: int, all_lines: list[dict], unproven: list, ctx: dict,
                          plays_of, pit_by_pid: dict, bdl_to_mlbam: dict) -> int:
    """⚠️ A pitching line with no evidence in it (`_pitching_line_evidence`) is
    admitted only when the game's plays show the pitcher:
      • a play's `pitcher_id` is the line's balldontlie id, or an alias of the
        same player (`bdl_to_mlbam`) — the pitcher on the mound: across 1,060
        games of 2026 plays it is A in every "A pitches to B" (80,404) and the
        incoming pitcher in every "A relieved B" (7,144), always on the fielding
        team; or
      • the plays name the pitcher AND that last name belongs to exactly ONE
        player among every line of the game — the steals rule.
    Plays that can't be read admit no one. `unproven` is the list of (our
    player id, /stats line). Returns rows admitted."""
    if not unproven:
        return 0
    try:
        plays = plays_of()
        named = _pitchers_named_in_plays(plays)
        on_mound = {p.get("pitcher_id") for p in plays if p.get("pitcher_id") is not None}
    except Exception as exc:
        log.warning("plays for game %d unavailable, %d pitching line(s) without evidence dropped: %s",
                    game_id, len(unproven), exc)
        return 0
    owners: dict = {}
    for ln in all_lines:
        owners.setdefault(_surname_key((ln.get("player") or {}).get("last_name")), set()).add(
            (ln.get("player") or {}).get("id"))
    admitted = 0
    for mlbam, stat in unproven:
        last = _surname_key((stat.get("player") or {}).get("last_name"))
        ids = {b for b, m in bdl_to_mlbam.items() if m == mlbam} | {(stat.get("player") or {}).get("id")}
        if (ids & on_mound) or (last and last in named and len(owners.get(last, ())) == 1):
            pit = _parse_bdl_pitching_gamelog(stat, ctx, named_in_plays=True)
            if pit is not None:
                pit_by_pid.setdefault(mlbam, []).append(pit)
                admitted += 1
        else:
            log.info("fetch_bdl_game_stats(%d): %s's pitching line has no evidence and no play "
                     "shows the pitcher — dropped", game_id, (stat.get("player") or {}).get("full_name"))
    return admitted


def _fill_sb_cs_from_plays(game_id: int, all_lines: list[dict], chosen: list, game: dict,
                           plays_of=None) -> int:
    """⚠️ For lines balldontlie shipped WITHOUT detail only: SB and CS from its
    own play-by-play. `chosen` is the list of (batting row, its /stats line).
    Nothing is filled unless the plays could be read and the feed is provably
    complete (_plays_complete). Then:
      • a steal is CREDITED only when the runner's last name belongs to exactly
        ONE player among every line of the game, and no overturned call names
        the runner;
      • 0 is written — for every player, a shared last name included (Isaac,
        2026-10-18) — only when no steal or caught-stealing play could
        plausibly be the player: no token of the surname appears in any such play
        (_steal_play_tokens / _surname_tokens, accent- and suffix-blind).
    Otherwise SB/CS stay NULL. Returns rows filled."""
    targets = [(row, line) for row, line in chosen if _no_detail(line)]
    if not targets:
        return 0
    try:
        plays = (plays_of or (lambda: _fetch_bdl_plays(game_id)))()
    except Exception as exc:
        log.warning("plays for game %d unavailable, SB/CS left NULL: %s", game_id, exc)
        return 0
    if not _plays_complete(plays, game):
        log.info("plays for game %d not provably complete, SB/CS left NULL", game_id)
        return 0
    events = _steal_events(plays)
    in_steal_plays = _steal_play_tokens(plays)
    names: dict = {}
    for ln in all_lines:
        names.setdefault(_surname_key((ln.get("player") or {}).get("last_name")), set()).add(
            (ln.get("player") or {}).get("id"))
    filled = 0
    for row, line in targets:
        surname = (line.get("player") or {}).get("last_name")
        last = _surname_key(surname)
        if not last:
            continue
        ev = events.get(last, set())
        if ev and len(names.get(last, ())) == 1:
            row["SB"] = sum(1 for e in ev if e[2] == "SB")
            row["CS"] = sum(1 for e in ev if e[2] == "CS")
        elif ev is not None and not (_surname_tokens(surname) & in_steal_plays):
            row["SB"], row["CS"] = 0, 0
        else:
            continue
        filled += 1
    return filled


def _known_count(row: dict) -> int:
    return sum(1 for v in row.values() if v is not None)


def _bdl_to_mlbam_map(db) -> dict[int, int]:
    """{bdl_id: mlbam_player_id} from both bio tables. Two-way
    players (Ohtani: same bdl_id stamped on both tables) end up
    keying to the same MLBAM id from either side — the merge is
    a no-op.

    ⚠️ A bdl_id on two DIFFERENT player_ids maps to neither. It used to map to
    whichever row the query returned last, so a game landed on one man one night
    and, after a re-stamp, on the other the next — and both copies stayed."""
    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    shared = _shared_bdl_ids(db)
    if shared:
        log.warning("_bdl_to_mlbam_map: %d bdl_id(s) held by two of our ids, not mapped: %s",
                    len(shared), sorted(shared))
    out: dict[int, int] = {}
    for row in (
        db.query(_Player.player_id, _Player.bdl_id)
        .filter(_Player.bdl_id.isnot(None))
        .all()
    ):
        if row.bdl_id is not None and int(row.bdl_id) not in shared:
            out[int(row.bdl_id)] = int(row.player_id)
    for row in (
        db.query(_Pitcher.player_id, _Pitcher.bdl_id)
        .filter(_Pitcher.bdl_id.isnot(None))
        .all()
    ):
        if row.bdl_id is not None and int(row.bdl_id) not in shared:
            # Don't clobber a batter mapping (preserves two-way
            # player precedence matching `_latest_team_info`).
            out.setdefault(int(row.bdl_id), int(row.player_id))
    return out


def _bdl_game_ctx(game: dict, fallback_date: Optional[str] = None) -> dict:
    """Pre-compute the game-level context the row parsers need:
    game_id (string), game_date (date), season (int), home and
    away team names + final-runs counts.

    `game_date` is derived from BDL's UTC start-time ISO string
    converted to US/Eastern — MLB schedules off ET, so a 10:10pm-PT
    game (UTC 02:10 next day) belongs to the ET evening it started
    on. Falls back to the caller's `fallback_date` only when BDL's
    timestamp is unparseable."""
    game_date: Optional[datetime.date] = None
    game_start: Optional[datetime.datetime] = None
    raw_iso = game.get("date") or ""
    if raw_iso:
        try:
            # BDL ships e.g. "2026-05-20T02:10:00.000Z". `fromisoformat`
            # in Python 3.11+ accepts the Z directly; we replace
            # defensively in case the runtime is older.
            dt = datetime.datetime.fromisoformat(raw_iso.replace("Z", "+00:00"))
            game_date = dt.astimezone(_MLB_LOCAL_TZ).date()
            game_start = dt.astimezone(datetime.timezone.utc)
        except (TypeError, ValueError):
            game_date = None
    if game_date is None and fallback_date:
        try:
            game_date = datetime.date.fromisoformat(fallback_date)
        except ValueError:
            game_date = None
    home = game.get("home_team") or {}
    away = game.get("away_team") or {}
    home_data = game.get("home_team_data") or {}
    away_data = game.get("away_team_data") or {}
    return {
        "game_id":         str(game.get("id")),
        "_game":           game,     # the record itself (final score, inning scores)
        "game_date":       game_date,
        # The start time orders a doubleheader (stored as game_start); checked
        # against the first play of every 2026 doubleheader, 25/25.
        "game_start":      game_start,
        "season":          _to_int(game.get("season")) or (game_date.year if game_date else None),
        "home_team_id":    home.get("id"),
        "away_team_id":    away.get("id"),
        # BDL ships THREE different "name" shapes for a team:
        # `name` is the short franchise tag ("Rangers"), `display_name`
        # is the full city + nickname ("Texas Rangers"), and stat rows
        # use a fourth field — `team_name` — which carries the DISPLAY
        # name, not the short name. `_resolve_side` checks all three
        # to absorb the inconsistency.
        "home_team_name":          home.get("name"),
        "away_team_name":          away.get("name"),
        "home_team_display_name":  home.get("display_name"),
        "away_team_display_name":  away.get("display_name"),
        "home_team_abbr":  home.get("abbreviation"),
        "away_team_abbr":  away.get("abbreviation"),
        "home_runs":       _to_int(home_data.get("runs")),
        "away_runs":       _to_int(away_data.get("runs")),
    }


def _resolve_side(stat: dict, ctx: dict) -> Optional[str]:
    """Determine which side (home/away) the player played for in
    this game. The stat row's `team_name` field carries BDL's DISPLAY
    name ("Texas Rangers"), not the short franchise tag ("Rangers"),
    so we match against both `home_team_name` (short) AND
    `home_team_display_name` (long) to absorb the inconsistency.
    Returns "home" / "away" or None when unresolvable."""
    team_name = (stat.get("team_name") or "").strip()
    if not team_name:
        # Fall back to the nested team id on `player.team`. Note:
        # this is the player's CURRENT team, not necessarily the
        # team they played for in this game (for mid-season trades),
        # so it's a best-effort fallback.
        team_id = (stat.get("player") or {}).get("team") or {}
        tid = team_id.get("id")
        if tid is None:
            return None
        if tid == ctx.get("home_team_id"): return "home"
        if tid == ctx.get("away_team_id"): return "away"
        return None
    # Try both name shapes — BDL is inconsistent (see `_bdl_game_ctx`).
    home_names = {ctx.get("home_team_name"), ctx.get("home_team_display_name")}
    away_names = {ctx.get("away_team_name"), ctx.get("away_team_display_name")}
    if team_name in home_names: return "home"
    if team_name in away_names: return "away"
    log.warning(
        "_resolve_side: stat team_name=%r matched neither home=%r "
        "(display=%r) nor away=%r (display=%r) for game %s",
        team_name,
        ctx.get("home_team_name"), ctx.get("home_team_display_name"),
        ctx.get("away_team_name"), ctx.get("away_team_display_name"),
        ctx.get("game_id"),
    )
    return None


# Batting counting stats that BDL's season_stats payload omits but the
# per-game logs carry — summed from batting_gamelogs into player_seasons.
#
# H IS DELIBERATELY NOT HERE. It was, and it was the one member of this
# list BDL actually ships (`batting_h`) — the same set `_parse_bdl_batter_row`
# already documents as absent. Summing it from the logs overwrote BDL's
# value while BA / OBP / SLG / OPS / TB / RBI stayed at BDL's, so the season
# row contradicted itself: Brice Turang's 2026 row read H=124 beside
# BA=.2568, which is 123/479. 34 of 637 rows with an AB carried that split
# (7% of players with AB>=200), and Game Logs — which sums the same rows and
# recomputes rates — reported a different OPS from Overview and Career.
#
# The gap is real but it belongs to the LOGS, not to this rollup: a game-log
# row is written once and never re-read, so an official-scorer reversal
# (AB unchanged, H and RBI flip by one) is baked in permanently. Fixing it
# here only spread the stale value onto the season row. Do NOT re-add H to
# close a logs-vs-BDL gap — re-pull the affected date instead
# (`/admin/backfill-bdl-gamelogs`, which overwrites via `db.merge`).
_BATTING_COUNTING_FIELDS = ("PA", "HBP", "SF", "CS", "IBB", "GIDP", "SH")

# Batting fields whose NULL is unknown on ANY row, activity or not: a steal
# happens on a pinch runner's row, which has no AB and no BB (Isaac, 2026-10-18).
_ANY_ROW_UNKNOWN = ("SB", "CS")


def _apply_counting_aggregation(
    db, *, season: int, player_id: Optional[int],
    season_table: str, gamelog_table: str, fields: tuple,
) -> int:
    """Shared engine for `recalculate_batting_counting` /
    `recalculate_pitching_counting` — sum the counting fields BDL's season_stats
    omits from the per-game logs into the season row.

    CURRENT season (`season >= _current_year()`) — OVERWRITE: one combined UPDATE,
    each field = the bare game-log SUM. The logs are the freshest source. Unchanged
    from the original (bare-subquery SET, which writes correctly in Postgres).

    PAST seasons — FILL-NULL: ONE UPDATE PER FIELD, the same bare SUM guarded by
    `WHERE "F" IS NULL`. This REPLACES the old
    `SET "F" = COALESCE(<season_table>."F", (SELECT SUM…))` form, which — with the
    target column self-referenced in the SET RHS — MATCHES the row but does NOT
    write the value in Postgres (confirmed against Cade Smith: seasons_updated=1
    yet R/HBP stayed null). The `WHERE "F" IS NULL` guard gives the identical
    fill-null-only protection (legacy non-null values are never touched) using only
    the bare-subquery SET the overwrite path proves works. Per-field (not one
    combined UPDATE) is REQUIRED: a single field's null-guard on a combined SET
    would skip filling a sibling null field, or clobber a sibling's non-null legacy
    value.

    Returns rows matched (overwrite) / total field-cells filled (fill-null; a row
    with two null fields counts twice). The `EXISTS` guard means rows without game
    logs for the year are never touched."""
    overwrite = season >= _current_year()
    player_filter = (
        f"AND {season_table}.player_id = :player_id" if player_id is not None else ""
    )
    params: dict = {"season": season}
    if player_id is not None:
        params["player_id"] = player_id

    # ⚠️ AN UNKNOWN CELL IS NOT A ZERO (Isaac's "activity" rule, 2026-10-16).
    # A game-log cell is NULL when balldontlie didn't ship the value. On a row
    # with ACTIVITY — a batting row with AB or BB above 0, or any pitching row
    # (every one is a game pitched) — that NULL could hide a real count, so the
    # player's season field becomes NULL ("—") rather than a short sum. On a
    # batting row with no AB and no BB (a defensive substitute or pinch runner)
    # it counts as 0 — EXCEPT SB and CS (Isaac, 2026-10-18): a pinch runner's
    # row has no AB and no BB and is exactly where a steal happens, so a NULL
    # SB or CS is unknown on ANY row. balldontlie's season stats ship none of
    # these fields (checked 2026-10-16), so there is no better source.
    def activity(f: str) -> str:
        if gamelog_table != "batting_gamelogs" or f in _ANY_ROW_UNKNOWN:
            return "TRUE"
        return '(COALESCE(g."AB", 0) > 0 OR COALESCE(g."BB", 0) > 0)'

    def _sum(f: str) -> str:
        return (
            f"(CASE WHEN EXISTS (SELECT 1 FROM {gamelog_table} g "
            f"WHERE g.player_id = {season_table}.player_id "
            f'AND g.season = {season_table}.year AND g."{f}" IS NULL AND {activity(f)}) '
            f"THEN NULL ELSE "
            f'(SELECT SUM(COALESCE(g."{f}", 0)) FROM {gamelog_table} g '
            f"WHERE g.player_id = {season_table}.player_id "
            f"AND g.season = {season_table}.year) END)"
        )

    exists = (
        f"EXISTS (SELECT 1 FROM {gamelog_table} g "
        f"WHERE g.player_id = {season_table}.player_id "
        f"AND g.season = {season_table}.year)"
    )

    if overwrite:
        set_clause = ",\n          ".join(f'"{f}" = {_sum(f)}' for f in fields)
        sql = _sa_text(
            f"UPDATE {season_table} SET\n          {set_clause}\n"
            f"        WHERE year = :season\n"
            f"          AND {exists}\n"
            f"          {player_filter}"
        )
        return db.execute(sql, params).rowcount or 0

    total = 0
    for f in fields:
        sql = _sa_text(
            f'UPDATE {season_table} SET\n          "{f}" = {_sum(f)}\n'
            f'        WHERE year = :season\n'
            f'          AND "{f}" IS NULL\n'
            f"          AND {exists}\n"
            f"          {player_filter}"
        )
        total += db.execute(sql, params).rowcount or 0
    return total


def recalculate_batting_counting(
    db, season: int, player_id: Optional[int] = None,
) -> int:
    """Aggregate the per-game batting counting stats BDL's season_stats
    omits — PA / HBP / SF / CS / IBB / GIDP / SH — from
    `batting_gamelogs` into the matching `player_seasons` row. H is NOT
    among them: BDL ships `batting_h`, so it stays BDL's (see
    `_BATTING_COUNTING_FIELDS`). Returns the
    number of season rows updated. Caller owns the session/commit.

    Overwrite vs. fill, scoped by season:
      • CURRENT season (`season >= _current_year()`): each field is
        OVERWRITTEN with the game-log SUM. Mid-season the logs are the
        freshest, most accurate source — this is what corrects a stale
        bref-seed value (e.g. a GIDP frozen at last night's number, or
        the pre-game-log seed Aaron Judge carried).
      • PAST seasons: COALESCE-only (fill NULLs, never overwrite). Game
        logs exist back to 2006, but their historical totals can be
        incomplete and the GIDP/SH columns are NULL until those old logs
        are re-ingested — overwriting would clobber the authoritative
        Lahman/bref season totals with partial (or zeroed) sums. Filling
        only nulls keeps history safe.

    The EXISTS guard means rows WITHOUT game logs for the year are never
    touched (so a Lahman-only historical row, or a current row before its
    logs land, is left alone rather than zeroed)."""
    return _apply_counting_aggregation(
        db, season=season, player_id=player_id,
        season_table="player_seasons", gamelog_table="batting_gamelogs",
        fields=_BATTING_COUNTING_FIELDS,
    )


# Pitcher counterpart to `_BATTING_COUNTING_FIELDS`. BDL's season_stats omits R
# (runs allowed) and HBP for pitchers, but the per-game `/stats` carries them
# (`p_runs` → R, `pitching_hbp` → HBP) and the parser already stores them on
# `pitching_gamelogs`, so they can be summed up. WP and BK come from the lines;
# CG, SHO and GF are set per game at ingest (`_flag_complete_games`,
# `_flag_games_finished`). BFP is `batters_faced` from the lines: BDL's
# season_stats has no batters faced, so the season row's BF was otherwise a
# spring snapshot nothing refreshed (515 of 569 stored 2026 values, 2026-10-27).
_PITCHING_COUNTING_FIELDS = ("R", "HBP", "WP", "BK", "CG", "SHO", "GF", "BFP")


def recalculate_pitching_counting(
    db, season: int, player_id: Optional[int] = None,
) -> int:
    """Pitcher analog of `recalculate_batting_counting`: aggregate the counting
    stats BDL's season_stats omits — R / HBP — from `pitching_gamelogs` into the
    matching `pitcher_seasons` row. Returns the number of season rows updated.
    Caller owns the session/commit.

    The per-game data already exists (the gamelog parser reads `p_runs` → R and
    `pitching_hbp` → HBP), so unlike the batting-IBB case NO gamelog backfill is
    needed — only this rollup, which the current pipeline was missing.

    Overwrite vs. fill, scoped by season (identical to the batting aggregator):
      • CURRENT season (`season >= _current_year()`): each field is OVERWRITTEN
        with the game-log SUM — the logs are the freshest, most accurate source,
        and repair-built rows (e.g. Cade Smith) land with these NULL.
      • PAST seasons: COALESCE-only (fill NULLs, never overwrite), so the
        authoritative legacy Lahman/bref R/HBP are never clobbered by a partial
        game-log sum.

    The EXISTS guard means rows WITHOUT game logs for the year are never touched
    (a Lahman-only historical row, or a current row before its logs land, is
    left alone rather than zeroed)."""
    return _apply_counting_aggregation(
        db, season=season, player_id=player_id,
        season_table="pitcher_seasons", gamelog_table="pitching_gamelogs",
        fields=_PITCHING_COUNTING_FIELDS,
    )


def recalculate_pitching_fip(db, season: int, player_id: Optional[int] = None) -> int:
    """FIP on `pitcher_seasons` for the CURRENT season, from the stored HR, BB, HBP,
    SO and IP. Run it after `recalculate_pitching_counting`, which supplies HBP (BDL's
    season line has none — FIP built from that line alone left hit batters out of every
    2026 figure). An unknown component makes FIP unknown. Past seasons are left alone.
    Returns rows updated. Caller owns the session/commit."""
    if season < _current_year():
        return 0
    q = db.query(_PitcherSeason).filter(_PitcherSeason.year == season, _PitcherSeason.IP > 0)
    if player_id is not None:
        q = q.filter(_PitcherSeason.player_id == player_id)
    updated = 0
    for r in q.all():
        parts = (r.HR, r.BB, r.HBP, r.SO)
        r.FIP = None if None in parts else _fip(*parts, float(r.IP))
        updated += 1
    return updated


def pitcher_ids_to_refresh(db, season: int) -> list[int]:
    """Every pitcher the season refresh covers: anyone with a pitching season, plus anyone with a
    pitching game log this `season`. ⚠️ A position player's first pitching outing leaves a game log
    but no `pitchers` row, so he was never asked about and had no pitching line (28 of them in 2026):
    his `pitchers` row is copied from `players` here. Commits when it adds one."""
    from database.models import Pitcher as _P, PitchingGameLog as _L, Player as _B
    logged = {pid for (pid,) in db.query(_L.player_id).filter(_L.season == season).distinct()}
    missing = logged - {pid for (pid,) in db.query(_P.player_id).filter(_P.player_id.in_(logged))}
    bio = [c.name for c in _P.__table__.columns if c.name in _B.__table__.columns and not c.name.startswith("heat_")]
    for b in db.query(_B).filter(_B.player_id.in_(missing)).order_by(_B.player_id):
        db.add(_P(**{**{c: getattr(b, c) for c in bio}, "position": "P"}))
        log.info("[pitchers] %s (%s) pitched in %s: added his pitcher record", b.name, b.player_id, season)
    if missing:
        db.commit()
    return sorted(logged | {pid for (pid,) in db.query(_PitcherSeason.player_id).distinct()})


def _carried_over_pitching(db, season: int) -> dict[int, dict]:
    """{player_id: last year's line} for players with NO pitching game log in `season`.
    BDL answers with a player's most recent pitching season whatever year is asked for,
    so a hitter who pitched once last year gets that line again as this year's."""
    from sqlalchemy import text as _text
    rows = db.execute(_text(
        'SELECT player_id, "G", "IP", "ER", "H", "BB", "SO" FROM pitcher_seasons p WHERE year = :y AND "IP" > 0 '
        "AND NOT EXISTS (SELECT 1 FROM pitching_gamelogs g WHERE g.player_id = p.player_id AND g.season = :s)"),
        {"y": season - 1, "s": season}).mappings().all()
    return {r["player_id"]: dict(r) for r in rows}


def _carried_over_batting(db, season: int) -> dict[int, dict]:
    """The same for batting: last year's line of every player with no plate appearance in this
    `season`'s game logs (a pitcher who batted once last year got that at-bat again; five in 2026)."""
    from sqlalchemy import text as _text
    rows = db.execute(_text(
        'SELECT player_id, "AB", "R", "H", "HR", "RBI", "BB", "SO" FROM player_seasons p WHERE year = :y AND "AB" > 0 '
        "AND NOT EXISTS (SELECT 1 FROM batting_gamelogs g WHERE g.player_id = p.player_id AND g.season = :s "
        'AND COALESCE(g."PA", 0) + COALESCE(g."AB", 0) + COALESCE(g."BB", 0) > 0)'),
        {"y": season - 1, "s": season}).mappings().all()
    return {r["player_id"]: dict(r) for r in rows}


def _is_carried_over_batting(entry: dict, last: Optional[dict]) -> bool:
    """True when `entry` is last year's batting line again. G is left out: balldontlie sends 1."""
    return bool(last) and all(entry.get(k) == last[k] for k in ("AB", "R", "H", "HR", "RBI", "BB", "SO"))


def _is_carried_over(entry: dict, last: Optional[dict]) -> bool:
    """True when `entry` is last year's line again (see `_carried_over_pitching`)."""
    if not last or entry.get("IP") is None:
        return False
    return (abs(float(entry["IP"]) - float(last["IP"])) < 0.01
            and all(entry.get(k) == last[k] for k in ("G", "ER", "H", "BB", "SO")))


def correct_debut_years(db, season: int) -> int:
    """Set `mlb_debut` to `season` for every player whose first games are in it. Returns rows changed.

    A new player's bio comes from balldontlie, whose `debut_year` is often a year early (157 of 2026's
    rookies said 2025, so search showed "2025–2026"). Our own season rows decide instead. Left alone: a
    man with games in an earlier season, one who appeared in an earlier postseason, and one whose full
    debut date is in another year. Caller owns the session/commit."""
    from sqlalchemy import text as _text
    changed = 0
    for table in ("players", "pitchers"):
        changed += db.execute(_text(f"""
            UPDATE {table} p SET mlb_debut = :y
            WHERE p.mlb_debut < :y
              AND (p.debut IS NULL OR left(p.debut, 4) = CAST(:y AS text))
              AND (EXISTS (SELECT 1 FROM player_seasons s WHERE s.player_id = p.player_id AND s.year = :y AND s."G" > 0)
                OR EXISTS (SELECT 1 FROM pitcher_seasons s WHERE s.player_id = p.player_id AND s.year = :y AND s."G" > 0))
              AND NOT EXISTS (SELECT 1 FROM player_seasons s WHERE s.player_id = p.player_id AND s.year < :y AND s."G" > 0)
              AND NOT EXISTS (SELECT 1 FROM pitcher_seasons s WHERE s.player_id = p.player_id AND s.year < :y AND s."G" > 0)
              AND NOT EXISTS (SELECT 1 FROM postseason_batting_gamelogs g WHERE g.player_id = p.player_id AND g.season < :y)
              AND NOT EXISTS (SELECT 1 FROM postseason_pitching_gamelogs g WHERE g.player_id = p.player_id AND g.season < :y)
        """), {"y": season}).rowcount
    return changed


def recalculate_batting_rates(db, season: int, player_id: Optional[int] = None) -> int:
    """Compute the advanced batting RATE columns — wOBA, K_pct, BB_pct, ISO —
    on `player_seasons` for `season` from the stored components. BDL's
    season_stats omits these, so current-season rows otherwise land NULL
    (blank career rows + empty wOBA/K%/BB%/ISO leaderboards for the year).

    Overwrites for the season (the season's components are the live truth,
    same philosophy as `recalculate_batting_counting`). Run it AFTER the
    counting aggregation so the components (PA/SO/HBP/SF/IBB…) are correct.
    Uses the STANDARD wOBA linear weights (uBB = BB - IBB, singles), matching
    the bref builder in `_compute_batting_advanced`. Returns rows updated.

    Caller owns the session/commit."""
    q = db.query(_PlayerSeason).filter(_PlayerSeason.year == season)
    if player_id is not None:
        q = q.filter(_PlayerSeason.player_id == player_id)

    # For the current season an unknown component (NULL from the counting
    # aggregation's activity rule) makes every rate built on it unknown — never
    # a rate over a short denominator. Past seasons keep their stored rates.
    current = season >= _current_year()
    updated = 0
    for r in q.all():
        if r.PA is None and current:
            r.K_pct = r.BB_pct = r.wOBA = None
            updated += 1
            continue
        pa = r.PA or 0
        if pa <= 0:
            continue
        r.K_pct  = round((r.SO or 0) / pa, 3)
        r.BB_pct = round((r.BB or 0) / pa, 3)

        # ISO = SLG - AVG (both stored from BDL); skip if either missing.
        if r.SLG is not None and r.BA is not None:
            r.ISO = round(r.SLG - r.BA, 3)

        if current and None in (r.IBB, r.HBP, r.SF):
            r.wOBA = None
            updated += 1
            continue
        ab  = r.AB or 0
        ubb = (r.BB or 0) - (r.IBB or 0)
        hbp = r.HBP or 0
        sf  = r.SF or 0
        den = ab + ubb + sf + hbp
        if den > 0:
            singles = (r.H or 0) - (r.doubles or 0) - (r.triples or 0) - (r.HR or 0)
            num = (0.69 * ubb + 0.72 * hbp + 0.89 * singles
                   + 1.27 * (r.doubles or 0) + 1.62 * (r.triples or 0)
                   + 2.10 * (r.HR or 0))
            r.wOBA = round(num / den, 3)
        updated += 1

    return updated


def _parse_bdl_batting_gamelog(stat: dict, ctx: dict) -> Optional[dict]:
    """One BDL `/stats` row → `batting_gamelogs` row dict. Returns
    None for a pitching line with no batting activity. A zero-PA row
    with no pitching line (defensive sub, pinch runner) IS returned,
    with its PA as shipped — possibly null. Caller stamps
    `player_id` from the bdl→mlbam map; this function leaves
    that key out."""
    # Skip pure pitching rows — they're identified by a non-null
    # IP. The batter side of a two-way appearance will be in a
    # separate row in the same response.
    if stat.get("ip") is not None and (stat.get("at_bats") is None
                                       and stat.get("plate_appearances") is None):
        return None
    if not _batted(stat.get("plate_appearances"), stat.get("at_bats"), stat.get("bb")) \
            and stat.get("ip") is not None:
        # No batting activity on a row that carries a pitching line — a
        # pitcher's pitching-only game (Ohtani on a start without the DH).
        # MLB's game log leaves those out too.
        #
        # ⚠️ A row with NO pitching line is kept even at zero PA: that is a
        # defensive substitute or a pinch runner (Seager 06-30, Foscue
        # 05-29), and MLB's game log lists the game. Dropping them is what
        # left the gamelog short of G for every everyday bench player.
        return None

    side = _resolve_side(stat, ctx)
    if side is None or ctx.get("game_date") is None:
        return None
    is_home = side == "home"
    team_score = ctx["home_runs"] if is_home else ctx["away_runs"]
    opp_score  = ctx["away_runs"] if is_home else ctx["home_runs"]
    opp_abbr   = ctx["away_team_abbr"] if is_home else ctx["home_team_abbr"]

    result: Optional[str]
    if team_score is None or opp_score is None:
        result = None
    elif team_score > opp_score: result = "W"
    elif team_score < opp_score: result = "L"
    else:                         result = "T"

    return {
        "game_id":    ctx["game_id"],
        "game_date":  ctx["game_date"],
        "game_start": ctx.get("game_start"),
        "season":     ctx["season"],
        "opponent":   opp_abbr,
        "home_away":  "H" if is_home else "A",
        "result":     result,
        "team_score": team_score,
        "opp_score":  opp_score,
        "PA":         _to_int(stat.get("plate_appearances")),
        "AB":         _to_int(stat.get("at_bats")),
        "R":          _to_int(stat.get("runs")),
        "H":          _to_int(stat.get("hits")),
        "doubles":    _to_int(stat.get("doubles")),
        "triples":    _to_int(stat.get("triples")),
        "HR":         _to_int(stat.get("hr")),
        "RBI":        _to_int(stat.get("rbi")),
        "BB":         _to_int(stat.get("bb")),
        "IBB":        _to_int(stat.get("intentional_walks")),
        "SO":         _to_int(stat.get("k")),
        "SB":         _to_int(stat.get("stolen_bases")),
        "CS":         _to_int(stat.get("caught_stealing")),
        "HBP":        _to_int(stat.get("hit_by_pitch")),
        "SF":         _to_int(stat.get("sac_flies")),
        "GIDP":       _to_int(stat.get("gidp")),
        "SH":         _to_int(stat.get("sac_bunts")),
        # ⚠️ BDL DOES ship it (`left_on_base`, measured 2026-10-17 on every
        # detailed line); this was hardcoded None on a wrong assumption. Null
        # when balldontlie hasn't the detailed box score for the game.
        "LOB":        _to_int(stat.get("left_on_base")),
    }


def _bdl_pitching_hbp(stat: dict) -> Optional[int]:
    """Pitcher hit-by-pitch from a BDL `/stats` row. The per-game
    `/stats` payload uses `p_`-prefixed pitching keys (p_hits, p_bb,
    p_k, p_hr, …), so HBP comes through as `p_hbp`; we fall back to the
    season-stats-style `pitching_hbp` key in case the per-game shape
    mirrors it for this field. Returns None when neither is present
    (older rows / BDL not shipping it for that game)."""
    raw = stat.get("p_hbp")
    if raw is None:
        raw = stat.get("pitching_hbp")
    return _to_int(raw)


def _pitching_line_evidence(stat: dict, ip_dec: float) -> bool:
    """The line itself shows the pitcher pitched: an out, a batter faced, or any
    pitch, hit, walk, run, hit batter or strikeout. ⚠️ balldontlie ships some real
    appearances with NONE of it — 0 IP, `batters_faced` null, every count 0
    (Kerkering 2026-08-02, "Orion Kerkering pitches to Pete Alonso") — and some
    lines for pitchers who never appeared at all (Hurter 2026-04-15: no play
    names the pitcher). Those are decided by the plays (`_admit_named_pitchers`)."""
    bf = _to_int(stat.get("batters_faced"))
    return bool((bf and bf > 0) or ip_dec > 0 or any(
        (_to_int(stat.get(f)) or 0) > 0
        for f in ("p_k", "pitch_count", "p_hits", "p_bb", "p_runs", "pitching_hbp")))


def _parse_bdl_pitching_gamelog(stat: dict, ctx: dict, *, named_in_plays: bool = False) -> Optional[dict]:
    """BDL `/stats` row → `pitching_gamelogs` row dict. Returns
    None when the row has no pitching activity (IP is null) or
    the IP string can't be parsed.

    BDL ships `ip` in MLB baseball notation ("5.2" = 5⅔ innings,
    "0.1" = ⅓ inning) — confirmed for both the season-stats and
    per-game stats endpoints (`pitching_era * IP_decimal / 9` only
    reconciles with reported ERA under the baseball-notation
    interpretation). Run through `_ip_str_to_decimal` so DB rows
    store the true decimal (5.667) and downstream rate math isn't
    ~2% off.
    """
    ip = stat.get("ip")
    if ip is None:
        return None
    ip_dec = _ip_str_to_decimal(ip)
    if ip_dec is None:
        return None
    # A pitcher who recorded no out still pitched if the line shows anything
    # else (Milner 06-25: IP 0, three hits, BF 3), or if the game's plays show
    # the pitcher (`named_in_plays`, decided in fetch_bdl_game_stats).
    if not named_in_plays and not _pitching_line_evidence(stat, ip_dec):
        return None

    side = _resolve_side(stat, ctx)
    if side is None or ctx.get("game_date") is None:
        return None
    is_home = side == "home"
    opp_abbr = ctx["away_team_abbr"] if is_home else ctx["home_team_abbr"]

    # Decisions arrive as SEPARATE fields, and a pitcher can take two at once:
    # 2026 has 235 loss + blown save, 68 win + blown save, 25 loss + hold. Each
    # is stored in its own column (W/L/SV/HLD/BS/GS, NULL when not shipped);
    # `result` is only the display string, and a win or loss is never hidden
    # behind a hold or a blown save: W > L > S > H > BS > ND.
    dec = {col: _to_int(stat.get(f)) for col, f in (
        ("W", "wins"), ("L", "losses"), ("SV", "saves"), ("HLD", "holds"),
        ("BS", "blown_saves"), ("GS", "games_started"))}
    if   dec["W"]:   result = "W"
    elif dec["L"]:   result = "L"
    elif dec["SV"]:  result = "S"
    elif dec["HLD"]: result = "H"
    elif dec["BS"]:  result = "BS"
    else:            result = "ND"

    return {
        "game_id":   ctx["game_id"],
        "game_date": ctx["game_date"],
        "game_start": ctx.get("game_start"),
        "season":    ctx["season"],
        "opponent":  opp_abbr,
        "home_away": "H" if is_home else "A",
        "result":    result,
        # ip_dec was already converted from BDL's baseball-notation
        # form ("5.2" = 5⅔) to true decimal (5.667) at the top of
        # this function via `_ip_str_to_decimal`.
        "IP":        ip_dec,
        "H":         _to_int(stat.get("p_hits")),
        "R":         _to_int(stat.get("p_runs")),
        "ER":        _to_int(stat.get("er")),
        "BB":        _to_int(stat.get("p_bb")),
        "SO":        _to_int(stat.get("p_k")),
        "HR":        _to_int(stat.get("p_hr")),
        "HBP":       _bdl_pitching_hbp(stat),
        # ⚠️ BDL DOES ship `wild_pitches` and `strikes` on /stats (every line of
        # every game sampled 2026-10-17); both were hardcoded None on a wrong
        # assumption, which left every balldontlie-sourced row without them.
        "WP":        _to_int(stat.get("wild_pitches")),
        "BK":        _to_int(stat.get("balks")),
        "BFP":       _to_int(stat.get("batters_faced")),
        "pitches":   _to_int(stat.get("pitch_count")),
        "strikes":   _to_int(stat.get("strikes")),
        **dec,
    }


def _is_pitching_line(stat: dict) -> bool:
    """A /stats line with any pitching field shipped — the whole-box count CG
    is judged on (mapped or not)."""
    return any(stat.get(k) is not None for k in ("ip", "pitch_count", "p_k"))


def _flag_complete_games(all_lines: list[dict], pit_by_pid: dict, ctx: dict) -> None:
    """CG / SHO on each pitching row: a complete game is a start that is the ONLY
    pitching line of his team in balldontlie's whole box — counted over every
    line, mapped or not, never over our rows (four 2026 starters look complete
    in our rows only because a reliever's row is missing). SHO is a CG with no
    runs. Checked against balldontlie's team totals: CG and team shutouts match
    for all 30 clubs in 2026."""
    from collections import Counter
    per_side = Counter()
    for stat in all_lines:
        if _is_pitching_line(stat):
            per_side[_resolve_side(stat, ctx)] += 1
    for rows in pit_by_pid.values():
        for r in rows:
            side = "home" if r.get("home_away") == "H" else "away"
            cg = 1 if (r.get("GS") == 1 and per_side[side] == 1) else 0
            r["CG"] = cg
            r["SHO"] = 1 if (cg and r.get("R") == 0) else 0


def _game_finishers(plays: list[dict]) -> dict:
    """{'H': bdl id, 'A': bdl id} — the pitcher whose FIRST appearance for that
    side comes last, plays ordered by (inning, order). Not the last play's
    pitcher: balldontlie posts stray plays late (an inning-7 pitch numbered after
    the final out; a replaced pitcher's pitches listed after his reliever's).
    On 1,060 games of 2026 this credits all 625 saves to the finisher."""
    out = {}
    ordered = sorted(plays, key=lambda p: (p.get("inning") or 0, p.get("order") or 0))
    for half, side in (("Top", "H"), ("Bottom", "A")):      # the home side pitches the top
        first: dict = {}
        for i, p in enumerate(x for x in ordered if x.get("inning_type") == half and x.get("pitcher_id")):
            first.setdefault(p["pitcher_id"], i)
        if first:
            out[side] = max(first, key=first.get)
    return out


def _flag_games_finished(game_id: int, pit_by_pid: dict, bdl_to_mlbam: dict, plays_of) -> None:
    """GF on each pitching row: 1 for the side's finisher when he didn't start
    (a complete game is not a game finished), else 0. NULL on every row of a
    side the plays don't cover — unknown, never 0."""
    try:
        fin = _game_finishers(plays_of())
    except Exception as exc:                          # noqa: BLE001
        log.warning("fetch_bdl_game_stats(%d): plays unreadable, GF unknown: %s", game_id, exc)
        fin = {}
    fin_pid = {side: bdl_to_mlbam.get(int(b)) for side, b in fin.items()}
    for pid, rows in pit_by_pid.items():
        for r in rows:
            side = r.get("home_away")
            if side not in fin:
                r["GF"] = None
                continue
            r["GF"] = 1 if (fin_pid[side] == pid and r.get("GS") != 1) else 0


_DECISION_COLS = ("W", "L", "SV", "HLD", "BS")


def _decisions_shipped(stat_lines) -> bool:
    """Whether a FINAL game's /stats lines carry its decisions: some pitcher —
    mapped by us or not — has a win or a loss. ⚠️ balldontlie ships 0, not
    null, when it hasn't the decisions: 12 games of 2026-05-01..07 credit no
    win, loss or save to anyone, while its team totals and standings count
    them. A final game always has a winner and a loser, so none at all means
    the decisions were not shipped."""
    pit = [s for s in stat_lines if s.get("ip") is not None]
    return not pit or any((_to_int(s.get("wins")) or 0) > 0 or (_to_int(s.get("losses")) or 0) > 0
                          for s in pit)


def _unship_decisions(rows) -> None:
    """Decisions not shipped: W/L/SV/HLD/BS and the result become NULL
    (unknown), never the 0 balldontlie sent. GS is not a decision and stays."""
    for r in rows:
        for c in _DECISION_COLS:
            r[c] = None
        r["result"] = None


def fetch_bdl_game_stats(
    game_id: int, bdl_to_mlbam: dict[int, int], ctx: dict, *, gf_stored: bool = False,
) -> tuple[dict[int, list[dict]], dict[int, list[dict]]]:
    """Fetch all per-player stat lines for one BDL game and bucket
    them by MLBAM player_id. Returns (batting_by_pid, pitching_by_pid).
    Rows whose `player.id` isn't in `bdl_to_mlbam` are silently
    skipped — they're real BDL players we just haven't mapped yet.

    Paginates via `meta.next_cursor`; per_page=100 is enough for
    typical 25v25 games, but two-way players push some games over."""
    bat_by_pid: dict[int, list[dict]] = {}
    pit_by_pid: dict[int, list[dict]] = {}
    cursor: Optional[int] = None
    total_rows = 0
    page = 0
    all_lines: list[dict] = []
    line_of: dict = {}
    unproven: list = []        # (our id, line): pitched per the IP field, no evidence in the line
    while True:
        page += 1
        # BDL silently ignores `game_id` (singular) on /stats — the
        # endpoint paginates the global firehose when sent that way,
        # which is how we saw cursor reach 64,000+ for a single game.
        # The plural array form is the one that actually filters
        # (verified by curl test). `_bdl_get_json` urlencodes with
        # doseq=True, so the list value expands to `game_ids[]=X`.
        params: dict = {"game_ids[]": [game_id], "per_page": 100}
        if cursor is not None:
            params["cursor"] = cursor
        log.info(
            "fetch_bdl_game_stats(%d): fetching page %d (cursor=%s)",
            game_id, page, cursor,
        )
        try:
            data = _bdl_get_json("stats", params)
        except Exception as exc:
            # Full traceback so a transient network / auth / rate-
            # limit issue shows the failure point. Previously this
            # was a one-line warning that just said "fetch failed"
            # without the cause.
            log.exception(
                "BDL /stats fetch failed for game %d page %d: %s",
                game_id, page, exc,
            )
            break
        rows = data.get("data") or []
        total_rows += len(rows)
        all_lines.extend(rows)
        for stat in rows:
            bdl_pid = (stat.get("player") or {}).get("id")
            if bdl_pid is None:
                continue
            mlbam = bdl_to_mlbam.get(int(bdl_pid))
            if mlbam is None:
                continue
            bat = _parse_bdl_batting_gamelog(stat, ctx)
            if bat is not None:
                bat_by_pid.setdefault(mlbam, []).append(bat)
                line_of[id(bat)] = stat
            pit = _parse_bdl_pitching_gamelog(stat, ctx)
            if pit is not None:
                pit_by_pid.setdefault(mlbam, []).append(pit)
                line_of[id(pit)] = stat
            elif stat.get("ip") is not None and _ip_str_to_decimal(stat.get("ip")) is not None \
                    and not _pitching_line_evidence(stat, _ip_str_to_decimal(stat.get("ip"))):
                unproven.append((mlbam, stat))
        cursor = (data.get("meta") or {}).get("next_cursor")
        if cursor is None:
            break
    # The plays are read at most once per game, for whichever needs them first.
    plays_memo: list = []

    def plays_of() -> list[dict]:
        if not plays_memo:
            plays_memo.append(_fetch_bdl_plays(game_id))
        return plays_memo[0]

    n_named = _admit_named_pitchers(game_id, all_lines, unproven, ctx, plays_of, pit_by_pid, bdl_to_mlbam)
    if n_named:
        log.info("fetch_bdl_game_stats(%d): %d pitching line(s) without evidence admitted — "
                 "the plays show the pitcher", game_id, n_named)
    # One appearance per player per game: an aliased player (two balldontlie
    # records) can arrive twice — keep the line with more known fields, never sum.
    for by in (bat_by_pid, pit_by_pid):
        for pid, rows in by.items():
            if len(rows) > 1:
                by[pid] = [max(rows, key=_known_count)]
    chosen = [(r, line_of[id(r)]) for rows in bat_by_pid.values() for r in rows if id(r) in line_of]
    n_sb = _fill_sb_cs_from_plays(game_id, all_lines, chosen, ctx.get("_game") or {}, plays_of)
    if n_sb:
        log.info("fetch_bdl_game_stats(%d): SB/CS read from the plays for %d line(s) without detail",
                 game_id, n_sb)
    _flag_complete_games(all_lines, pit_by_pid, ctx)
    # GF needs the whole game's plays (~6 pages). A game whose stored rows already
    # carry GF (`gf_stored`, the nightly's 30-day re-read) skips that read unless
    # the plays were fetched anyway; its rows leave GF None and keep-known holds
    # the stored value.
    if gf_stored and not plays_memo:
        for rows in pit_by_pid.values():
            for r in rows:
                r["GF"] = None
    else:
        _flag_games_finished(game_id, pit_by_pid, bdl_to_mlbam, plays_of)
    if not _decisions_shipped(all_lines):
        log.warning("fetch_bdl_game_stats(%d): no winner or loser on any line — "
                    "decisions not shipped, stored as NULL", game_id)
        _unship_decisions([r for rs in pit_by_pid.values() for r in rs])
    log.info(
        "fetch_bdl_game_stats(%d): %d total stat rows across %d page(s) "
        "→ %d mapped batter rows, %d mapped pitcher rows",
        game_id, total_rows, page,
        sum(len(v) for v in bat_by_pid.values()),
        sum(len(v) for v in pit_by_pid.values()),
    )
    return bat_by_pid, pit_by_pid


# ⚠️ THE 2026 BDL INGEST CUTOVER. Before this date the 2026 gamelogs were
# written by the legacy MLB Stats API path, under bare six-digit gamePks —
# the whole pitching slate (~5,900 rows; BDL's pitching ingest was not
# working yet) and the zero-PA batting rows. BDL knows those games by its
# own ids, so re-running BDL ingest over them writes a SECOND copy of every
# game, and the (player_id, game_id) key cannot see it: the two copies have
# different game_ids. Nothing downstream would notice — G, streaks and the
# season overlay would just count the game twice.
#
# Hence two checks, both waived only by an explicit `allow_pre_cutover`:
#   • the requested date — refused outright before the cutover;
#   • each game's own ET date — a requested date is a UTC bucket, and the
#     05-19 bucket holds 05-18 ET night games, which are on the wrong side.
_BDL_INGEST_CUTOVER = datetime.date(2026, 5, 19)


def _before_bdl_cutover(d: datetime.date) -> bool:
    """True for a 2026 date the legacy MLB path owns. Other seasons are out
    of this guard's scope (2020-2025 are Retrosheet ids throughout)."""
    return d.year == _BDL_INGEST_CUTOVER.year and d < _BDL_INGEST_CUTOVER


def _gf_stored_games(game_ids) -> set:
    """Ids (as strings) of games whose stored pitching rows all carry GF, so the
    re-read can skip the plays GF needs. Any failure reads as "none": the plays
    are then read, never skipped on a guess."""
    try:
        with connection.get_session() as db:
            return {r[0] for r in db.execute(_sa_text(
                'SELECT game_id FROM pitching_gamelogs WHERE game_id = ANY(:g) '
                'GROUP BY game_id HAVING bool_and("GF" IS NOT NULL)'),
                {"g": [str(x) for x in game_ids if x is not None]})}
    except Exception as exc:                          # noqa: BLE001
        log.warning("_gf_stored_games: lookup failed, GF plays will be read: %s", exc)
        return set()


def save_bdl_gamelogs_for_date(
    date_str: str, *, allow_pre_cutover: bool = False,
) -> dict:
    """Walk every BDL final game on `date_str` (yyyy-mm-dd, local),
    fetch each game's full stat sheet, and upsert into
    `batting_gamelogs` / `pitching_gamelogs`. Rate-limited via
    `_BDL_RATE_LIMIT_SLEEP` between game calls.

    Idempotent — the row PK (player_id, game_id) means re-running
    on a date that's already loaded is a no-op upsert.

    Refuses 2026 dates before `_BDL_INGEST_CUTOVER`, and skips any game
    whose own ET date falls before it, unless `allow_pre_cutover` — see
    the note on that constant."""
    try:
        requested = datetime.date.fromisoformat(date_str)
    except ValueError:
        requested = None
    if requested is not None and _before_bdl_cutover(requested) and not allow_pre_cutover:
        log.warning(
            "save_bdl_gamelogs_for_date(%s): refused — before the %s BDL ingest "
            "cutover; pass allow_pre_cutover to override",
            date_str, _BDL_INGEST_CUTOVER,
        )
        return {"status": "refused_pre_cutover", "date": date_str,
                "games": 0, "bat_rows": 0, "pit_rows": 0,
                "skipped_unmapped_players": 0}
    log.info("save_bdl_gamelogs_for_date: starting game log fetch for %s", date_str)
    if not connection.db_available():
        log.warning("save_bdl_gamelogs_for_date(%s): DATABASE_URL not configured", date_str)
        return {"status": "no_db"}
    _get_bdl_key()

    games = fetch_bdl_games_for_date(date_str, finals_only=True)
    if not games:
        log.info("save_bdl_gamelogs_for_date(%s): no final games to ingest", date_str)
        return {
            "status":      "ok",
            "date":        date_str,
            "games":       0,
            "bat_rows":    0,
            "pit_rows":    0,
            "skipped_unmapped_players": 0,
            "skipped_pre_cutover":      0,
        }

    game_ids = [g.get("id") for g in games]
    log.info(
        "save_bdl_gamelogs_for_date(%s): %d final games: %s",
        date_str, len(games), game_ids,
    )

    with connection.get_session() as db:
        bdl_to_mlbam = _gamelog_bdl_map(db)   # aliases included: game lines only
    log.info(
        "save_bdl_gamelogs_for_date(%s): %d BDL→MLBAM mappings loaded",
        date_str, len(bdl_to_mlbam),
    )

    total_bat = 0
    total_pit = 0
    skipped: int = 0
    skipped_pre_cutover = 0
    gf_stored = _gf_stored_games(game_ids)
    for i, g in enumerate(games):
        game_id = g.get("id")
        if game_id is None:
            continue
        log.info(
            "save_bdl_gamelogs_for_date(%s): game %d/%d — fetching stats for game %s",
            date_str, i + 1, len(games), game_id,
        )
        ctx = _bdl_game_ctx(g, fallback_date=date_str)
        if (not allow_pre_cutover and ctx.get("game_date") is not None
                and _before_bdl_cutover(ctx["game_date"])):
            log.info(
                "save_bdl_gamelogs_for_date(%s): game %s skipped — ET date %s "
                "is before the BDL ingest cutover",
                date_str, game_id, ctx["game_date"],
            )
            skipped_pre_cutover += 1
            continue
        try:
            kw = {"gf_stored": True} if str(game_id) in gf_stored else {}
            bat_by_pid, pit_by_pid = fetch_bdl_game_stats(int(game_id), bdl_to_mlbam, ctx, **kw)
        except Exception as exc:
            log.exception(
                "save_bdl_gamelogs_for_date(%s): game %s stat fetch raised: %s",
                date_str, game_id, exc,
            )
            continue
        log.info(
            "save_bdl_gamelogs_for_date(%s): game %s yielded %d batter rows, "
            "%d pitcher rows",
            date_str, game_id,
            sum(len(v) for v in bat_by_pid.values()),
            sum(len(v) for v in pit_by_pid.values()),
        )
        if bat_by_pid or pit_by_pid:
            try:
                with connection.get_session() as db:
                    for pid, rows in bat_by_pid.items():
                        crud.save_batting_gamelogs(db, pid, rows)
                        total_bat += len(rows)
                    for pid, rows in pit_by_pid.items():
                        crud.save_pitching_gamelogs(db, pid, rows)
                        total_pit += len(rows)
            except Exception as exc:
                log.exception(
                    "save_bdl_gamelogs_for_date(%s): DB upsert for game %s "
                    "raised: %s",
                    date_str, game_id, exc,
                )
        else:
            # Count games where every player was unmapped (or BDL
            # returned an empty stat sheet) so the operator sees
            # the coverage gap.
            skipped += 1

        if i < len(games) - 1:
            time.sleep(_BDL_RATE_LIMIT_SLEEP)

    return {
        "status":                    "ok",
        "date":                      date_str,
        "games":                     len(games),
        "bat_rows":                  total_bat,
        "pit_rows":                  total_pit,
        "skipped_unmapped_players":  skipped,
        "skipped_pre_cutover":       skipped_pre_cutover,
    }


def catch_up_player_gamelogs(pairs: list[tuple[int, int]], season: int) -> dict:
    """⚠️ THE CATCH-UP for players mapped tonight. A game line is saved only for a
    mapped player, so a mapping that arrives after a player's first games (the
    Chadwick step, `chadwick_daily`) leaves those games unfetched: the nightly
    re-reads 30 days, and nothing else ever goes back (Hector and Jose Rodriguez,
    mapped 2026-10-17: 41 batting and 4 pitching lines). Phase 5d was meant to
    cover this, but it only fired when the discover phase created a bio, which
    it no longer does.

    `pairs` is [(balldontlie id, our player id)]. For each: the player's season
    lines from `/stats?player_ids[]=&seasons[]=` (the player's alias ids too,
    `_gamelog_bdl_map`), then, for every regular-season final where a table
    lacks this player's row, the game's own sheet through `fetch_bdl_game_stats`
    — the nightly's parser, plays and all — saving ONLY this player's missing
    rows, through crud's keep-known save. A row we hold is never touched.

    Pre-cutover games are included: the legacy MLB-id rows the 05-19 cutover
    guarded are gone. If this player still holds one (a six-digit gamePk), the
    pre-cutover games are skipped and logged rather than doubled. Returns counts
    for the nightly log."""
    from database.models import BattingGameLog, PitchingGameLog
    out = {"players": len(pairs), "lines": 0, "games_filled": 0, "bat_rows": 0, "pit_rows": 0,
           "skipped_pre_cutover": 0, "done": [], "failed": []}
    if not pairs or not connection.db_available():
        return out
    with connection.get_session() as db:
        full = _gamelog_bdl_map(db)
    for bdl_id, mlbam in pairs:
        # ⚠️ ONE PLAYER'S FAILURE IS HIS ALONE. An unguarded request used to end the whole function —
        # every player after him too — and nobody was passed in again the next night (he was mapped by
        # then), so those games were never fetched. Failures are returned (`failed`) for the nightly's
        # pending list, which retries them (see `catchup_pending_*`).
        try:
            _catch_up_one(bdl_id, mlbam, full, season, out)
            out["done"].append((int(bdl_id), int(mlbam)))
        except Exception as exc:  # noqa: BLE001
            log.exception("catch_up_player_gamelogs: bdl %s -> %s failed: %s", bdl_id, mlbam, exc)
            out["failed"].append((int(bdl_id), int(mlbam)))
    return out


def _catch_up_one(bdl_id: int, mlbam: int, full: dict, season: int, out: dict) -> None:
    """One player's catch-up (catch_up_player_gamelogs); raises on a failed request."""
    from database.models import BattingGameLog, PitchingGameLog
    ids = sorted({b for b, m in full.items() if m == mlbam} | {int(bdl_id)})
    lines: list[dict] = []
    cursor = None
    while True:
        params: dict = {"player_ids[]": ids, "seasons[]": [season], "per_page": 100}
        if cursor is not None:
            params["cursor"] = cursor
        page = _bdl_get_json("stats", params)
        lines.extend(ln for ln in (page.get("data") or [])
                     if (ln.get("player") or {}).get("id") in ids)
        cursor = (page.get("meta") or {}).get("next_cursor")
        if cursor is None:
            break
    out["lines"] += len(lines)
    with connection.get_session() as db:
        held = {m.__tablename__: {str(r[0]) for r in db.query(m.game_id).filter(
                    m.player_id == mlbam, m.season == season).all()}
                for m in (BattingGameLog, PitchingGameLog)}
    legacy = any(len(g) == 6 and g.isdigit() for t in held.values() for g in t)
    # A game is worth a fetch when we hold no row of this player's for it, or
    # the line has a pitching line and we hold no pitching row.
    pitched = {int(ln["game_id"]) for ln in lines if ln.get("ip") is not None and ln.get("game_id") is not None}
    game_ids = sorted({int(ln["game_id"]) for ln in lines if ln.get("game_id") is not None})
    missing = [g for g in game_ids
               if (str(g) not in held["batting_gamelogs"] and str(g) not in held["pitching_gamelogs"])
               or (g in pitched and str(g) not in held["pitching_gamelogs"])]
    for gid in missing:
        game = _bdl_get_json(f"games/{gid}", {})
        game = game.get("data", game)
        if game.get("season_type") != "regular" or game.get("status") != "STATUS_FINAL":
            continue
        ctx = _bdl_game_ctx(game)
        if legacy and ctx.get("game_date") and _before_bdl_cutover(ctx["game_date"]):
            out["skipped_pre_cutover"] += 1
            continue
        bat, pit = fetch_bdl_game_stats(gid, {i: mlbam for i in ids}, ctx)
        bat_rows = [r for r in bat.get(mlbam, []) if r["game_id"] not in held["batting_gamelogs"]]
        pit_rows = [r for r in pit.get(mlbam, []) if r["game_id"] not in held["pitching_gamelogs"]]
        if not (bat_rows or pit_rows):
            continue
        out["games_filled"] += 1
        with connection.get_session() as db:
            if bat_rows:
                crud.save_batting_gamelogs(db, mlbam, bat_rows)
            if pit_rows:
                crud.save_pitching_gamelogs(db, mlbam, pit_rows)
        out["bat_rows"] += len(bat_rows)
        out["pit_rows"] += len(pit_rows)
        time.sleep(_BDL_RATE_LIMIT_SLEEP)
    log.info("catch_up_player_gamelogs: bdl %s -> %s: %d lines, %d games checked",
             ids, mlbam, len(lines), len(missing))


# The players still owed a catch-up, kept on the server's persistent volume: written BEFORE a night's
# catch-up runs (so a redeploy mid-run loses nobody) and trimmed to the failures after. A player is
# dropped after CATCHUP_MAX_TRIES nights, loudly.
CATCHUP_MAX_TRIES = 14


def catchup_pending_load(path: str) -> dict:
    """{"bdl:mlbam": tries} from `path`; {} when it doesn't exist or can't be read."""
    try:
        with open(path) as f:
            data = json.load(f)
        return {k: int(v) for k, v in data.items()} if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def catchup_pending_save(path: str, pending: dict) -> bool:
    """Write the pending list atomically; False (logged) when the volume isn't writable."""
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(pending, f, sort_keys=True)
        os.replace(tmp, path)
        return True
    except OSError as exc:
        log.warning("catch-up pending list %s not writable: %s", path, exc)
        return False


def run_catch_up_with_pending(new_pairs: list, season: int, path: str) -> dict:
    """Tonight's newly mapped players plus everyone still pending, caught up; the pending list
    keeps only the failures (each with one more try counted)."""
    pending = catchup_pending_load(path)
    for b, m in new_pairs:
        pending.setdefault(f"{int(b)}:{int(m)}", 0)
    catchup_pending_save(path, pending)                     # before the run: a crash loses nobody
    pairs = [tuple(int(x) for x in k.split(":")) for k in sorted(pending)]
    out = catch_up_player_gamelogs(pairs, season)
    left: dict = {}
    for b, m in out.get("failed", []):
        k = f"{b}:{m}"
        tries = pending.get(k, 0) + 1
        if tries >= CATCHUP_MAX_TRIES:
            log.error("catch-up: giving up on bdl %s -> %s after %d nights", b, m, tries)
            continue
        left[k] = tries
    catchup_pending_save(path, left)
    out["pending_after"] = len(left)
    return out


def backfill_bdl_gamelogs(
    start_date: str, end_date: str, *, allow_pre_cutover: bool = False,
) -> dict:
    """Walk dates from `start_date` through `end_date` (inclusive,
    `yyyy-mm-dd`) and call `save_bdl_gamelogs_for_date` for each.
    Resumable — already-loaded games are no-op upserts. Returns
    aggregated counts plus a per-date breakdown so the caller can
    spot failure days."""
    try:
        start = datetime.date.fromisoformat(start_date)
        end   = datetime.date.fromisoformat(end_date)
    except ValueError:
        return {"status": "bad_date_format"}
    if end < start:
        return {"status": "end_before_start"}

    per_day: list[dict] = []
    total_games = 0
    total_bat   = 0
    total_pit   = 0
    cur = start
    while cur <= end:
        try:
            result = save_bdl_gamelogs_for_date(
                cur.isoformat(), allow_pre_cutover=allow_pre_cutover)
        except Exception as exc:                     # one failed date is reported, the rest still run
            result = {"status": "error", "date": cur.isoformat(), "error": f"{type(exc).__name__}: {exc}"}
        per_day.append(result)
        total_games += int(result.get("games") or 0)
        total_bat   += int(result.get("bat_rows") or 0)
        total_pit   += int(result.get("pit_rows") or 0)
        cur += datetime.timedelta(days=1)

    return {
        "status":      "ok",
        "start_date":  start_date,
        "end_date":    end_date,
        "total_games": total_games,
        "total_bat_rows": total_bat,
        "total_pit_rows": total_pit,
        "per_day":     per_day,
    }


def backfill_pitching_hbp(season: int, max_games: Optional[int] = None) -> dict:
    """One-time backfill of pitcher HBP on `season` pitching_gamelogs.

    HBP wasn't parsed from BDL's per-game `/stats` historically, so every
    pre-existing row has `HBP IS NULL`. This re-fetches `/stats` for each
    distinct BDL game id that still has a null-HBP pitching row, reads the
    HBP straight off the raw stat line (via `_bdl_pitching_hbp`), maps the
    BDL player id to MLBAM, and fills only the NULL `HBP` cells — it does
    not re-parse or overwrite any other column. Idempotent and resumable.

    `max_games` caps how many games are processed in one call so a long
    in-season backfill can be chunked under the HTTP timeout; omit to
    process every affected game. `remaining` in the response reports how
    many affected games were left unprocessed when a cap was hit."""
    if not connection.db_available():
        return {"status": "no_db"}
    _get_bdl_key()

    from database.models import PitchingGameLog as _PGL

    with connection.get_session() as db:
        rows = (
            db.query(_PGL.game_id)
              .filter(_PGL.season == season)
              .filter(_PGL.HBP.is_(None))
              .distinct()
              .all()
        )
        all_game_ids = [r.game_id for r in rows]
        bdl_to_mlbam = _bdl_to_mlbam_map(db)

    remaining = 0
    if max_games is not None and max_games >= 0 and len(all_game_ids) > max_games:
        remaining = len(all_game_ids) - max_games
        game_ids = all_game_ids[:max_games]
    else:
        game_ids = all_game_ids

    if not game_ids:
        return {
            "status": "ok", "season": season,
            "games_processed": 0, "games_failed": 0,
            "rows_updated": 0, "remaining": remaining,
        }

    total_updated   = 0
    games_processed = 0
    games_failed    = 0

    for i, gid_str in enumerate(game_ids):
        # Stored game_id is a string; the BDL `/stats` filter needs the
        # int id. Non-numeric / out-of-range ids belong to the MLB Stats
        # API historical path, which BDL can't serve — skip them.
        try:
            gid_int = int(gid_str)
        except (TypeError, ValueError):
            continue

        hbp_by_pid: dict[int, int] = {}
        cursor: Optional[int] = None
        try:
            while True:
                params: dict = {"game_ids[]": [gid_int], "per_page": 100}
                if cursor is not None:
                    params["cursor"] = cursor
                data = _bdl_get_json("stats", params)
                for stat in (data.get("data") or []):
                    # Pitching lines only — identified by a non-null IP.
                    if stat.get("ip") is None:
                        continue
                    bdl_pid = (stat.get("player") or {}).get("id")
                    if bdl_pid is None:
                        continue
                    mlbam = bdl_to_mlbam.get(int(bdl_pid))
                    if mlbam is None:
                        continue
                    hbp = _bdl_pitching_hbp(stat)
                    if hbp is not None:
                        hbp_by_pid[mlbam] = hbp
                cursor = (data.get("meta") or {}).get("next_cursor")
                if cursor is None:
                    break
        except Exception as exc:
            log.exception("backfill_pitching_hbp: game %s fetch failed: %s", gid_str, exc)
            games_failed += 1
            continue
        games_processed += 1

        if hbp_by_pid:
            with connection.get_session() as db:
                for pid, hbp in hbp_by_pid.items():
                    updated = (
                        db.query(_PGL)
                          .filter(_PGL.player_id == pid)
                          .filter(_PGL.game_id   == gid_str)
                          .filter(_PGL.season    == season)
                          .filter(_PGL.HBP.is_(None))
                          .update({_PGL.HBP: hbp}, synchronize_session=False)
                    )
                    total_updated += int(updated or 0)
                db.commit()

        if i < len(game_ids) - 1:
            time.sleep(_BDL_RATE_LIMIT_SLEEP)

    return {
        "status":          "ok",
        "season":          season,
        "games_processed": games_processed,
        "games_failed":    games_failed,
        "rows_updated":    total_updated,
        "remaining":       remaining,
    }


def backfill_batting_ibb(season: int, max_games: Optional[int] = None) -> dict:
    """One-time backfill of batter IBB on `season` batting_gamelogs — the batter
    analog of `backfill_pitching_hbp`.

    IBB was hardcoded to NULL by the gamelog parser (a stale "BDL doesn't ship
    IBB" comment) even though BDL's per-game `/stats` carries `intentional_walks`,
    so every pre-fix row has `IBB IS NULL`. This re-fetches `/stats` for each
    distinct BDL game id that still has a null-IBB batting row, reads
    `intentional_walks` off the raw stat line, maps the BDL player id to MLBAM,
    and fills ONLY the NULL `IBB` cells — no other column is touched. Idempotent
    and resumable.

    CURRENT-SEASON ONLY by design (the endpoint never passes a past season):
    past-season `player_seasons.IBB` is authoritative legacy data protected by
    `recalculate_batting_counting`'s fill-null-only path, so re-parsing past
    game logs is both unnecessary and risky. The current season is the ONLY one
    the aggregator OVERWRITES from game-log sums — which zeroed IBB while the
    logs were null — so it's the only season that needs this.

    When the season's affected games are all processed (`remaining == 0`), this
    also runs `recalculate_batting_counting` for `season` so the now-real IBB
    (and the other current-season counting fields) roll into `player_seasons`
    immediately, instead of waiting for the nightly.

    `max_games` caps games per call so a long run can be chunked under the HTTP
    timeout; `remaining` reports how many affected games were left when a cap was
    hit (the final chunk, `remaining == 0`, triggers the season rollup)."""
    if not connection.db_available():
        return {"status": "no_db"}
    _get_bdl_key()

    from database.models import BattingGameLog as _BGL

    with connection.get_session() as db:
        rows = (
            db.query(_BGL.game_id)
              .filter(_BGL.season == season)
              .filter(_BGL.IBB.is_(None))
              .distinct()
              .all()
        )
        all_game_ids = [r.game_id for r in rows]
        bdl_to_mlbam = _bdl_to_mlbam_map(db)

    remaining = 0
    if max_games is not None and max_games >= 0 and len(all_game_ids) > max_games:
        remaining = len(all_game_ids) - max_games
        game_ids = all_game_ids[:max_games]
    else:
        game_ids = all_game_ids

    if not game_ids:
        return {
            "status": "ok", "season": season,
            "games_processed": 0, "games_failed": 0,
            "rows_updated": 0, "remaining": remaining,
            "season_rows_recalculated": 0,
        }

    total_updated   = 0
    games_processed = 0
    games_failed    = 0

    for i, gid_str in enumerate(game_ids):
        # Stored game_id is a string; the BDL `/stats` filter needs the int id.
        # Non-numeric / out-of-range ids belong to the MLB Stats API historical
        # path, which BDL can't serve — skip them.
        try:
            gid_int = int(gid_str)
        except (TypeError, ValueError):
            continue

        ibb_by_pid: dict[int, int] = {}
        cursor: Optional[int] = None
        try:
            while True:
                params: dict = {"game_ids[]": [gid_int], "per_page": 100}
                if cursor is not None:
                    params["cursor"] = cursor
                data = _bdl_get_json("stats", params)
                for stat in (data.get("data") or []):
                    # Batting lines only — a pure pitching line (ip present, no
                    # AB/PA) has no batting_gamelogs row to fill. Mirrors
                    # `_parse_bdl_batting_gamelog`'s guard.
                    if (stat.get("ip") is not None
                            and stat.get("at_bats") is None
                            and stat.get("plate_appearances") is None):
                        continue
                    bdl_pid = (stat.get("player") or {}).get("id")
                    if bdl_pid is None:
                        continue
                    mlbam = bdl_to_mlbam.get(int(bdl_pid))
                    if mlbam is None:
                        continue
                    ibb = _to_int(stat.get("intentional_walks"))
                    if ibb is not None:
                        ibb_by_pid[mlbam] = ibb
                cursor = (data.get("meta") or {}).get("next_cursor")
                if cursor is None:
                    break
        except Exception as exc:
            log.exception("backfill_batting_ibb: game %s fetch failed: %s", gid_str, exc)
            games_failed += 1
            continue
        games_processed += 1

        if ibb_by_pid:
            with connection.get_session() as db:
                for pid, ibb in ibb_by_pid.items():
                    updated = (
                        db.query(_BGL)
                          .filter(_BGL.player_id == pid)
                          .filter(_BGL.game_id   == gid_str)
                          .filter(_BGL.season    == season)
                          .filter(_BGL.IBB.is_(None))
                          .update({_BGL.IBB: ibb}, synchronize_session=False)
                    )
                    total_updated += int(updated or 0)
                db.commit()

        if i < len(game_ids) - 1:
            time.sleep(_BDL_RATE_LIMIT_SLEEP)

    # Roll the filled game-log IBB into player_seasons once the season is fully
    # backfilled (final chunk). recalculate_batting_counting OVERWRITES the
    # current season from game-log sums, so this is where 2026 IBB becomes real.
    season_rows_recalculated = 0
    if remaining == 0:
        with connection.get_session() as db:
            season_rows_recalculated = recalculate_batting_counting(db, season)
            db.commit()

    return {
        "status":                   "ok",
        "season":                   season,
        "games_processed":          games_processed,
        "games_failed":             games_failed,
        "rows_updated":             total_updated,
        "remaining":                remaining,
        "season_rows_recalculated": season_rows_recalculated,
    }


def find_missing_doubleheaders(season: int) -> dict:
    """Scan BDL's `/games` for `season`, group by
    `(date, away_team, home_team)`, surface any matchup BDL shipped
    more than once for the same date — those are doubleheaders —
    and report whether each doubleheader's BDL game ids are present
    in our `batting_gamelogs` table.

    Drives a targeted re-backfill: the operator passes any
    `missing_dates` to `POST /admin/backfill-bdl-gamelogs` to
    re-ingest only the dates we know are short a game. Idempotent
    — safe to call any time, no DB writes.

    Paginates `/games` via `meta.next_cursor` with `per_page=100`.
    Filters to `season_type == "regular"`; spring training and
    postseason aren't in our gamelog scope.
    """
    if not connection.db_available():
        raise RuntimeError("DATABASE_URL is not configured")

    games: list[dict] = []
    cursor: Optional[int] = None
    page = 0
    while True:
        page += 1
        params: dict = {"seasons[]": [season], "per_page": 100}
        if cursor is not None:
            params["cursor"] = cursor
        try:
            data = _bdl_get_json("games", params)
        except Exception as exc:
            log.exception(
                "find_missing_doubleheaders: /games page %d failed: %s",
                page, exc,
            )
            break
        page_rows = data.get("data") or []
        games.extend(
            g for g in page_rows if g.get("season_type") == "regular"
        )
        cursor = (data.get("meta") or {}).get("next_cursor")
        if cursor is None:
            break

    # Group by (date, away_team_name, home_team_name). BDL ships
    # `date` as an ISO-8601 UTC timestamp; the YYYY-MM-DD prefix is
    # sufficient for matchup grouping (a doubleheader's two games
    # share the same calendar date).
    by_match: dict[tuple, list[dict]] = {}
    for g in games:
        date = (g.get("date") or "")[:10]
        away = (g.get("away_team") or {}).get("name")
        home = (g.get("home_team") or {}).get("name")
        if not (date and away and home):
            continue
        by_match.setdefault((date, away, home), []).append(g)
    dh_groups = {k: v for k, v in by_match.items() if len(v) > 1}

    # Look up which DH game ids are already in batting_gamelogs.
    all_dh_ids: set[str] = set()
    for v in dh_groups.values():
        for g in v:
            gid = g.get("id")
            if gid is not None:
                all_dh_ids.add(str(gid))
    present: set[str] = set()
    if all_dh_ids:
        from sqlalchemy import bindparam, text
        stmt = text(
            "SELECT DISTINCT game_id FROM batting_gamelogs "
            "WHERE game_id IN :ids"
        ).bindparams(bindparam("ids", expanding=True))
        with connection.get_session() as db:
            rows = db.execute(stmt, {"ids": list(all_dh_ids)})
            present = {row[0] for row in rows}

    doubleheaders: list[dict] = []
    missing_dates: set[str] = set()
    for (date, away, home), group in sorted(dh_groups.items()):
        ids = [str(g.get("id")) for g in group if g.get("id") is not None]
        missing = [i for i in ids if i not in present]
        doubleheaders.append({
            "date":              date,
            "away_team":         away,
            "home_team":         home,
            "game_ids":          ids,
            "missing_game_ids":  missing,
        })
        if missing:
            missing_dates.add(date)

    return {
        "season":                          season,
        "total_games_scanned":             len(games),
        "doubleheaders_found":             len(doubleheaders),
        "doubleheaders_with_missing_rows": sum(
            1 for d in doubleheaders if d["missing_game_ids"]
        ),
        "missing_dates":                   sorted(missing_dates),
        "doubleheaders":                   doubleheaders,
    }




# ---------------------------------------------------------------------------
# Splits (last 5 / 10 / 15 / 30 / season)
# ---------------------------------------------------------------------------

def _aggregate_batting_window(games: list[dict]) -> dict:
    if not games:
        return {"G": 0, "AB": 0, "R": 0, "H": 0, "HR": 0, "RBI": 0, "BB": 0,
                "SO": 0, "BA": None, "OBP": None, "SLG": None, "OPS": None}
    s = {k: sum((g.get(k) or 0) for g in games) for k in
         ("AB", "R", "H", "doubles", "triples", "HR", "RBI",
          "BB", "SO", "SB", "HBP", "SF")}
    # ⚠️ ACTIVITY RULE: a cell left NULL (not shipped) on a game with AB or BB
    # makes that window total — and every rate on it — unknown ("—"), never short.
    # SB is unknown on any game (_ANY_ROW_UNKNOWN).
    unknown = {k for g in games if (g.get("AB") or 0) > 0 or (g.get("BB") or 0) > 0
               for k in ("doubles", "triples", "SB", "HBP", "SF") if g.get(k) is None}
    unknown |= {k for g in games for k in _ANY_ROW_UNKNOWN if k in s and g.get(k) is None}
    ab, h, hr, bb, hbp, sf = s["AB"], s["H"], s["HR"], s["BB"], s["HBP"], s["SF"]
    doubles, triples = s["doubles"], s["triples"]
    singles = h - doubles - triples - hr

    ba  = round(h / ab, 3) if ab > 0 else None
    obp_den = ab + bb + hbp + sf
    obp = round((h + bb + hbp) / obp_den, 3) if obp_den > 0 else None
    slg = round((singles + 2 * doubles + 3 * triples + 4 * hr) / ab, 3) if ab > 0 else None
    if unknown & {"HBP", "SF"}:
        obp = None
    if unknown & {"doubles", "triples"}:
        slg = None
    if "SB" in unknown:
        s["SB"] = None
    for k in ("SO", "RBI"):      # blank in Retrosheet for many 1898-1915 games
        if any(g.get(k) is None for g in games):
            s[k] = None
    ops = round(obp + slg, 3) if (obp is not None and slg is not None) else None

    return {
        "G":   len(games),
        "AB":  ab, "R": s["R"], "H": h, "HR": hr, "RBI": s["RBI"],
        "BB":  bb, "SO": s["SO"], "SB": s["SB"],
        "BA":  ba, "OBP": obp, "SLG": slg, "OPS": ops,
    }


def _aggregate_pitching_window(games: list[dict]) -> dict:
    if not games:
        return {"G": 0, "IP": 0.0, "H": 0, "R": 0, "ER": 0, "BB": 0, "SO": 0,
                "HR": 0, "ERA": None, "WHIP": None, "K_per9": None, "BB_per9": None}
    ip_dec = round(sum((g.get("IP") or 0.0) for g in games), 3)
    s = {k: sum((g.get(k) or 0) for g in games) for k in
         ("H", "R", "ER", "BB", "SO", "HR")}

    if any(g.get("ER") is None for g in games):
        s["ER"] = None           # not recorded for most 1903-1909 games: no ERA either
    era     = round(s["ER"] * 9 / ip_dec, 2) if ip_dec > 0 and s["ER"] is not None else None
    whip    = round((s["BB"] + s["H"]) / ip_dec, 2) if ip_dec > 0 else None
    k_per9  = round(s["SO"] * 9 / ip_dec, 2) if ip_dec > 0 else None
    bb_per9 = round(s["BB"] * 9 / ip_dec, 2) if ip_dec > 0 else None

    return {
        "G":  len(games),
        "IP": ip_dec,
        "H":  s["H"], "R": s["R"], "ER": s["ER"],
        "BB": s["BB"], "SO": s["SO"], "HR": s["HR"],
        "ERA": era, "WHIP": whip, "K_per9": k_per9, "BB_per9": bb_per9,
    }


def _gamelog_row_to_dict(row, columns_to_exclude=("player_id",)) -> dict:
    """Materialize a gamelog row to a JSON-friendly dict (dates → ISO strings)."""
    out = {}
    for c in row.__table__.columns:
        if c.key in columns_to_exclude:
            continue
        v = getattr(row, c.key)
        if isinstance(v, datetime.date):
            v = v.isoformat()
        out[c.key] = v
    return out


def _build_batting_splits(games: list[dict]) -> dict:
    """games are dicts (already in reverse-chrono order, season-filtered)."""
    return {
        "last_5":  _aggregate_batting_window(games[:5]),
        "last_10": _aggregate_batting_window(games[:10]),
        "last_15": _aggregate_batting_window(games[:15]),
        "last_30": _aggregate_batting_window(games[:30]),
        "season":  _aggregate_batting_window(games),
    }


def _build_pitching_splits(games: list[dict]) -> dict:
    return {
        "last_5":  _aggregate_pitching_window(games[:5]),
        "last_10": _aggregate_pitching_window(games[:10]),
        "last_15": _aggregate_pitching_window(games[:15]),
        "last_30": _aggregate_pitching_window(games[:30]),
        "season":  _aggregate_pitching_window(games),
    }


def get_batting_gamelog_response(
    player_id: int,
    season: Optional[int] = None,
    last_n: Optional[int] = None,
) -> Optional[dict]:
    """Read batting gamelogs from DB. Cache-miss fetch was removed in
    the App-Store-compliance cleanup — gamelogs only land via the
    nightly Phase 4 BDL-game-centric pipeline or the
    `/admin/backfill-bdl-gamelogs` one-shot. Returns reverse-chrono
    game list + splits block; None if no games found in DB."""
    if not connection.db_available():
        return None
    if season is None:
        season = display_season()

    with connection.get_session() as db:
        rows  = crud.get_batting_gamelogs(db, player_id, season=season)
        games = [_gamelog_row_to_dict(r) for r in rows]

    if not games:
        return None

    splits = _build_batting_splits(games)
    if last_n:
        games = games[:last_n]

    return {
        "player_id": player_id,
        "season":    season,
        "games":     games,
        "splits":    splits,
    }


def get_pitching_gamelog_response(
    player_id: int,
    season: Optional[int] = None,
    last_n: Optional[int] = None,
) -> Optional[dict]:
    if not connection.db_available():
        return None
    if season is None:
        season = display_season()

    with connection.get_session() as db:
        rows  = crud.get_pitching_gamelogs(db, player_id, season=season)
        games = [_gamelog_row_to_dict(r) for r in rows]

    if not games:
        return None

    splits = _build_pitching_splits(games)
    if last_n:
        games = games[:last_n]

    return {
        "player_id": player_id,
        "season":    season,
        "games":     games,
        "splits":    splits,
    }


def get_team_standings(year: int) -> list[dict]:
    if not connection.db_available():
        return []
    with connection.get_session() as db:
        rows = crud.get_team_standings(db, year)
        return [_row_to_dict(r, exclude=()) for r in rows]


def get_team_history(team_id: str) -> list[dict]:
    """Return year-by-year record for a franchise. Resolves teamID → franchID
    so relocations (e.g. MON → WSN) appear in one continuous history."""
    if not connection.db_available():
        return []
    with connection.get_session() as db:
        franch_id = crud.get_team_franchise(db, team_id)
        if franch_id is None:
            return []
        rows = crud.get_team_history_by_franchise(db, franch_id)
        return [_row_to_dict(r, exclude=()) for r in rows]


# Lahman `player_awards.award_name` → the canonical label this
# endpoint groups by. Same source strings as `_HEADLINE_AWARD_NAMES`
# above, but ROY keeps its full "Rookie of the Year" label here
# (the franchise-awards payload favors the spelled-out form).
_TEAM_AWARD_NAMES: dict[str, str] = {
    "Most Valuable Player": "MVP",
    "Cy Young Award":       "CY Young",
    "Rookie of the Year":   "Rookie of the Year",
    "Gold Glove":           "Gold Glove",
    "Silver Slugger":       "Silver Slugger",
}
# Display order for the grouped `awards` array (winners within each
# group are sorted year desc).
_TEAM_AWARD_ORDER: list[str] = [
    "MVP", "CY Young", "Rookie of the Year", "Gold Glove", "Silver Slugger",
]


def get_team_awards(team_id: str) -> Optional[dict]:
    """Major-award winners across a franchise's whole history,
    grouped by award type. Resolves teamID → franchID so relocations
    (e.g. MON → WSN) collapse into one franchise — same path as
    `/teams/{team_id}/history`.

    A winner is attributed to the franchise when the player has a
    `player_seasons` OR `pitcher_seasons` row for one of the
    franchise's Lahman team codes in the same year as the award
    (so a Gold Glove won the year a player was traded mid-season
    still counts for the team he logged time with). Pitchers live in
    `pitcher_seasons` only, so both tables are consulted.

    Returns `None` when the DB is unavailable or the team_id maps to
    no franchise; an empty `awards` list when the franchise has no
    qualifying winners."""
    if not connection.db_available():
        return None

    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player
    from database.models import PlayerAward as _PlayerAward
    from database.models import TeamSeason as _TeamSeason

    with connection.get_session() as db:
        franch_id = crud.get_team_franchise(db, team_id)
        if franch_id is None:
            return None

        # Every Lahman team code this franchise has worn — covers
        # relocations and rebrands so a trophy won under the old code
        # still attributes to the franchise.
        team_codes = {
            r.team_id for r in
            db.query(_TeamSeason.team_id)
              .filter(_TeamSeason.franch_id == franch_id)
              .distinct()
              .all()
        }
        if not team_codes:
            return {"team_id": team_id, "awards": []}

        # All major-award rows, league-agnostic. We narrow to this
        # franchise via the season-membership check below.
        award_rows = (
            db.query(
                _PlayerAward.player_id,
                _PlayerAward.year,
                _PlayerAward.award_name,
                _PlayerAward.league,
            )
            .filter(_PlayerAward.award_name.in_(_TEAM_AWARD_NAMES.keys()))
            .all()
        )
        if not award_rows:
            return {"team_id": team_id, "awards": []}

        # (player_id, year) pairs where the awarded player suited up
        # for one of the franchise's codes — union of batting +
        # pitching seasons, restricted to the award winners so the
        # scan stays small.
        award_player_ids = {r.player_id for r in award_rows}
        season_pairs: set[tuple[int, int]] = set()
        for model in (_PlayerSeason, _PitcherSeason):
            rows = (
                db.query(model.player_id, model.year)
                  .filter(model.player_id.in_(award_player_ids))
                  .filter(model.team.in_(team_codes))
                  .distinct()
                  .all()
            )
            season_pairs.update((r.player_id, r.year) for r in rows)

        kept = [r for r in award_rows if (r.player_id, r.year) in season_pairs]
        if not kept:
            return {"team_id": team_id, "awards": []}

        # Resolve display names. A player_id is shared across the
        # players / pitchers tables for two-way players; pure pitchers
        # only exist in `pitchers`, so both are consulted.
        kept_ids = {r.player_id for r in kept}
        name_map: dict[int, str] = {}
        for model in (_Player, _Pitcher):
            for pid, name in (
                db.query(model.player_id, model.name)
                  .filter(model.player_id.in_(kept_ids))
                  .all()
            ):
                name_map.setdefault(pid, name)

        grouped: dict[str, list[dict]] = {}
        for r in kept:
            label = _TEAM_AWARD_NAMES[r.award_name]
            grouped.setdefault(label, []).append({
                "year":      r.year,
                "player_id": r.player_id,
                "name":      name_map.get(r.player_id),
                "league":    r.league,
            })

    awards_out: list[dict] = []
    for label in _TEAM_AWARD_ORDER:
        winners = grouped.get(label)
        if not winners:
            continue
        # Year desc, then name as a stable tiebreaker for same-year
        # co-winners (e.g. shared Gold Gloves at different positions).
        winners.sort(key=lambda w: (-w["year"], w["name"] or ""))
        awards_out.append({"award": label, "winners": winners})

    return {"team_id": team_id, "awards": awards_out}


# ---------------------------------------------------------------------------
# Leaderboards — top N players for a given (stat, year, player_type)
# ---------------------------------------------------------------------------
# Stat → (DB column, sort direction, optional minimum-PA/IP filter).
# - ERA / WHIP sort ASC because lower is better; everything else DESC.
# - Rate stats (AVG / OBP / SLG / OPS / ERA / WHIP) get a pro-rated PA/IP
#   minimum so a single pinch-hit AB or a one-inning relief outing doesn't
#   crown the table.
# - API stat keys are the user-facing labels and map to the SQLAlchemy
#   column name when they differ ("AVG"→"BA", "2B"→"doubles", "3B"→"triples").
# - Note on HLD: pitcher_seasons has no `holds` column today, so the
#   leaderboard catalog can't include it without a schema migration.
_LEADERBOARD_BATTING: dict[str, tuple[str, str, Optional[str]]] = {
    "HR":  ("HR",      "desc", None),
    "AVG": ("BA",      "desc", "PA"),
    "RBI": ("RBI",     "desc", None),
    "OPS": ("OPS",     "desc", "PA"),
    "H":   ("H",       "desc", None),
    "R":   ("R",       "desc", None),
    "SB":  ("SB",      "desc", None),
    "BB":  ("BB",      "desc", None),
    "OBP": ("OBP",     "desc", "PA"),
    "SLG": ("SLG",     "desc", "PA"),
    "WAR": ("WAR",     "desc", None),
    # a hitter's WAR in its two parts (approved 2026-11-18); with our WAR they add up to WAR
    "oWAR": ("WAR_off", "desc", None),
    "dWAR": ("WAR_def", "desc", None),
    "2B":  ("doubles", "desc", None),
    "3B":  ("triples", "desc", None),
    "SO":  ("SO",      "desc", None),
    "PA":  ("PA",      "desc", None),
    "AB":  ("AB",      "desc", None),
    # Advanced rate stats — all stored columns on player_seasons, so they
    # rank directly. PA-qualified like the other batting rates. K% sorts
    # ASC (lower K-rate = better contact); BB%/wOBA/OPS+/ISO sort DESC.
    "wOBA": ("wOBA",     "desc", "PA"),
    "OPS+": ("OPS_plus", "desc", "PA"),
    "K%":   ("K_pct",    "asc",  "PA"),
    "BB%":  ("BB_pct",   "desc", "PA"),
    "ISO":  ("ISO",      "desc", "PA"),
}
_LEADERBOARD_PITCHING: dict[str, tuple[str, str, Optional[str]]] = {
    "ERA":  ("ERA",    "asc",  "IP"),
    "SO":   ("SO",     "desc", None),
    "W":    ("W",      "desc", None),
    "WHIP": ("WHIP",   "asc",  "IP"),
    "SV":   ("SV",     "desc", None),
    "IP":   ("IP",     "desc", None),
    "H":    ("H",      "desc", None),
    "BB":   ("BB",     "desc", None),
    "HR":   ("HR",     "desc", None),
    "WAR":  ("WAR",    "desc", None),
    "CG":   ("CG",     "desc", None),
    "SHO":  ("SHO",    "desc", None),
    # K/9 — column lives at `K_per9` on PitcherSeason; key matches
    # the "SO/9" label the career-table leader catalog uses (see
    # `_LEADER_PITCHING_STATS` above), so both lookups stay aligned.
    # IP-qualified so partial-season relievers don't crowd the
    # leaderboard with tiny-sample SO/9 outliers.
    "SO/9": ("K_per9", "desc", "IP"),
    # Advanced rate stats — stored columns on pitcher_seasons. ERA+ DESC
    # (higher = better vs league), FIP / BB9 ASC (lower better). IP-qualified.
    # NOTE: pitcher_seasons has no K%/BB% columns (only K/9, BB/9), so K%/BB%
    # aren't offered for pitchers without a schema add.
    "ERA+": ("ERA_plus", "desc", "IP"),
    "FIP":  ("FIP",      "asc",  "IP"),
    "BB/9": ("BB_per9",  "asc",  "IP"),
}

# Canonical team key (Lahman code) → matcher that picks up every
# stored variant for that franchise across the loaders.
#
# Storage in player_seasons / pitcher_seasons varies by source:
#   • Lahman load (historical) → Lahman codes ("NYA", "LAN", "FLO", …)
#   • The former nightly bref/bwar merge (current season) → city display names
#     ("New York", "Boston", "Atlanta") with the league column set
#     so two-team cities can be disambiguated.
# The leaderboard filter must accept both.
#
# `codes`        — exact-match codes (Lahman + any historical aliases).
# `cities`       — unambiguous city display names; matched directly.
# `city_league`  — (city, league) pairs for two-team cities ("Chicago",
#                  "Los Angeles", "New York") where the team column
#                  alone can't disambiguate AL vs NL.
_TEAM_FILTER_MATCHERS: dict[str, dict] = {
    "ARI": {"codes": ["ARI"],          "cities": ["Arizona"]},
    "ATL": {"codes": ["ATL"],          "cities": ["Atlanta"]},
    "BAL": {"codes": ["BAL"],          "cities": ["Baltimore"]},
    "BOS": {"codes": ["BOS"],          "cities": ["Boston"]},
    "CHA": {"codes": ["CHA"],          "city_league": [("Chicago",     "AL")]},
    "CHN": {"codes": ["CHN"],          "city_league": [("Chicago",     "NL")]},
    "CIN": {"codes": ["CIN"],          "cities": ["Cincinnati"]},
    "CLE": {"codes": ["CLE"],          "cities": ["Cleveland"]},
    "COL": {"codes": ["COL"],          "cities": ["Colorado"]},
    "DET": {"codes": ["DET"],          "cities": ["Detroit"]},
    "HOU": {"codes": ["HOU"],          "cities": ["Houston"]},
    "KCA": {"codes": ["KCA"],          "cities": ["Kansas City"]},
    "LAA": {"codes": ["LAA", "ANA", "CAL"], "city_league": [("Los Angeles", "AL")]},
    "LAN": {"codes": ["LAN", "BRO"],   "city_league": [("Los Angeles", "NL")]},
    "MIA": {"codes": ["MIA", "FLO"],   "cities": ["Miami"]},
    "MIL": {"codes": ["MIL", "ML4"],   "cities": ["Milwaukee"]},
    "MIN": {"codes": ["MIN"],          "cities": ["Minnesota"]},
    "NYA": {"codes": ["NYA"],          "city_league": [("New York",    "AL")]},
    "NYN": {"codes": ["NYN"],          "city_league": [("New York",    "NL")]},
    "OAK": {"codes": ["OAK", "ATH"],   "cities": ["Oakland", "Athletics"]},
    "PHI": {"codes": ["PHI"],          "cities": ["Philadelphia"]},
    "PIT": {"codes": ["PIT"],          "cities": ["Pittsburgh"]},
    "SDN": {"codes": ["SDN"],          "cities": ["San Diego"]},
    "SFN": {"codes": ["SFN"],          "cities": ["San Francisco"]},
    "SEA": {"codes": ["SEA"],          "cities": ["Seattle"]},
    "SLN": {"codes": ["SLN"],          "cities": ["St. Louis"]},
    "TBA": {"codes": ["TBA"],          "cities": ["Tampa Bay"]},
    "TEX": {"codes": ["TEX"],          "cities": ["Texas"]},
    "TOR": {"codes": ["TOR"],          "cities": ["Toronto"]},
    "WAS": {"codes": ["WAS", "MON"],   "cities": ["Washington"]},
}

# Backwards-compat alias the route still references for whitelist
# membership; iterating its keys is identical to iterating the matcher
# dict's keys so `team in _TEAM_FILTER_VARIANTS` still validates.
_TEAM_FILTER_VARIANTS = _TEAM_FILTER_MATCHERS

# Caller-facing team-code aliases → the canonical `_TEAM_FILTER_MATCHERS`
# key. The A's relocated (Oakland → Sacramento → eventual Vegas) but kept
# the same Lahman franchise; clients (and BDL) increasingly send "ATH",
# which has no matcher key of its own. Resolve it to "OAK", whose matcher
# already expands to both "OAK" and "ATH" rows. Normalize on input so the
# leaderboard endpoint accepts the alias instead of 400-ing on it.
_TEAM_CODE_ALIASES: dict[str, str] = {
    "ATH": "OAK",
}


def _resolve_team_alias(team: Optional[str]) -> Optional[str]:
    """Map a caller-supplied team code through `_TEAM_CODE_ALIASES`.
    Pass-through for codes that are already canonical (or unknown —
    validation happens separately)."""
    if team is None:
        return None
    return _TEAM_CODE_ALIASES.get(team, team)


def _team_filter_clause(table, team: str):
    """Build an OR clause that matches every storage variant for a
    franchise. Returns `None` when the team key is unknown so the
    caller can fall back to a plain equality (or treat it as a no-op
    filter — current callers raise 400 before this is reached)."""
    matcher = _TEAM_FILTER_MATCHERS.get(team)
    if matcher is None:
        return None
    clauses = []
    if matcher.get("codes"):
        clauses.append(table.team.in_(matcher["codes"]))
    if matcher.get("cities"):
        clauses.append(table.team.in_(matcher["cities"]))
    for city, league_code in matcher.get("city_league", []):
        clauses.append(and_(table.team == city, table.league == league_code))
    return or_(*clauses) if clauses else None

# MLB's standard rate-stat qualifiers, applied to completed seasons
# (3.1 PA per team game and 1.0 IP per team game over a 162-game schedule).
_QUALIFIER_PA_PER_GAME = 3.1
_QUALIFIER_IP_PER_GAME = 1.0
_FULL_SEASON_GAMES     = 162

# NOTE: team-scoped leaderboards used to apply a flat low qualifier
# (10 PA / 3 IP) so rate-stat boards weren't wiped out by the MLB-wide
# minimums. That made team AVG/ERA boards garbage — an 11-PA .545 topped
# the list. They now use the SAME qualifier as league-wide (pro-rated for
# season, 502/162 for all-time), so a team rate board shows the franchise's
# qualified regulars. Counting-stat boards are unaffected either way: their
# catalog `eligibility` is None, so `_ranked_unique_seasons` never applies a
# PA/IP filter to them (they self-qualify — you can't lead in HR on 11 PA).


def _qualifier_thresholds(db, year: int) -> tuple[int, float]:
    """Return (min_PA, min_IP) for rate-stat eligibility in `year`,
    pro-rated by the most games played by any team that season.

    For completed historical seasons this reproduces the standard 502 PA
    / 162 IP qualifying lines (give or take the schedule length). For an
    in-progress season it scales down so mid-season leaderboards aren't
    empty — at game 25 of 162 a batter needs 78 PA, a pitcher 25 IP.

    Falls back to a full 162-game schedule when team_seasons doesn't
    have a row for `year` yet (e.g. opening day before standings are
    saved). The pro-rated math then floors at zero, so an empty year
    still produces non-negative thresholds.
    """
    rows = crud.get_team_standings(db, year)
    games = []
    for r in rows:
        w, l = r.W, r.L
        if w is not None and l is not None:
            games.append(w + l)
    max_games = max(games) if games else _FULL_SEASON_GAMES
    if max_games <= 0:
        max_games = _FULL_SEASON_GAMES
    # math.ceil keeps the threshold strictly above the typical at-bat
    # so a 200-PA hitter at game 64 (3.1 × 64 = 198.4) still qualifies.
    min_pa = int(math.ceil(_QUALIFIER_PA_PER_GAME * max_games))
    min_ip = float(_QUALIFIER_IP_PER_GAME * max_games)
    return min_pa, min_ip


# Career-mode minimum qualifiers. Looser than per-season MLB rules
# because they accumulate across a whole career — a 1000 PA floor cuts
# pinch-hit-only utility guys without excluding genuine starters who
# had short careers (Joe DiMaggio still cleared this in 13 seasons).
# 500 IP is roughly 3 full-rotation seasons; relievers who never hit
# this don't belong in the all-time ERA / WHIP conversation.
_CAREER_MIN_PA = 1000
_CAREER_MIN_IP = 500.0

# Standard (modern) full-season qualifying thresholds for the all-time
# single-season rate-stat leaderboards. Used as a flat floor — we don't
# pro-rate by year-specific schedule length because the all-time list
# is dominated by modern seasons anyway, and pre-1961 short schedules
# rarely produced rate-stat leaders below this PA / IP bar.
_ALL_TIME_MIN_PA = 502
_ALL_TIME_MIN_IP = 162.0


def get_leaderboard(
    stat: str,
    year: Optional[int],
    player_type: str,
    mode: str = "season",
    limit: int = 25,
    league: Optional[str] = None,
    team: Optional[str] = None,
    year_from: Optional[int] = None,
    year_to: Optional[int] = None,
) -> Optional[dict]:
    """Top `limit` players for a given (stat, year/mode) on either
    batting or pitching seasons. Three modes:

      • `season`   — top single seasons for the given `year` (default).
      • `all_time` — top single seasons across every year; `year` is
                     ignored. Rate-stat qualifier is the flat modern
                     full-season floor (502 PA / 162 IP).
      • `career`   — aggregated career totals per player. Counting
                     stats are SUM, rate stats are computed from the
                     career totals (career AVG = SUM(H)/SUM(AB), etc.).
                     Rate-stat eligibility uses a career floor
                     (1000 PA for batters, 500 IP for pitchers).

    `league` filters at the season-row level — for career, that means
    only seasons in that league count toward the player's career
    aggregate. `team` filters likewise (expanded to all historical
    franchise variants), and remains useful even in career mode for
    "best-ever Yankees careers" type queries.

    Returns a response dict shaped like:
      {
        "stat": "HR", "mode": "season",
        "year": 2026 (null in all_time/career),
        "player_type": "batter",
        "league": "AL", "team": "NYA",
        "min_pa": 502, "min_ip": 162.0,
        "leaders": [
          {
            "rank": 1, "value": 54.0,
            "year": 2026 (null in career),
            "player": { ...PlayerSearchResult... }
          },
          ...
        ]
      }

    Returns None if the database is unreachable or the stat is unknown.
    """
    if not connection.db_available():
        return None

    # Resolve relocation aliases (e.g. "ATH" → "OAK") so every mode
    # below filters on the canonical franchise code.
    team = _resolve_team_alias(team)

    is_batter = player_type == "batter"
    catalog = _LEADERBOARD_BATTING if is_batter else _LEADERBOARD_PITCHING
    if stat not in catalog:
        return None

    if mode == "career":
        return _cached_leaderboard_career(
            stat=stat, is_batter=is_batter,
            limit=limit, league=league, team=team,
            year_from=year_from, year_to=year_to,
        )
    if mode == "all_time":
        return _leaderboard_all_time(
            stat=stat, is_batter=is_batter,
            limit=limit, league=league, team=team,
            year_from=year_from, year_to=year_to,
        )
    if year is None:
        return None
    # Season mode pins to a specific year — year_from/year_to are
    # ignored on purpose (the year filter is already maximally
    # specific).
    return _leaderboard_season(
        stat=stat, year=year, is_batter=is_batter,
        limit=limit, league=league, team=team,
    )


# Read-time defense against legacy (player_id, year) duplicates.
# A pre-PK ingest could write multiple rows for the same season
# (different stints, partial vs. merged stat rows, etc.), and the
# leaderboard query would surface all of them — "Sosa 1998 HR" might
# appear three times before deduping. The PK migration in
# connection.py is the structural fix; this helper is the defensive
# read-time guarantee.
def _DEDUPE_FETCH_LIMIT(limit: int) -> int:
    """Fetch this many rows from the DB so the per-pair dedupe below
    has enough headroom even when the historical data has 5–10 copies
    of the same season row. Cap at 500 so a malformed limit can't
    blow up the query."""
    return min(max(limit * 10, 100), 500)


def _dedupe_rows_by_player_year(rows, limit: int) -> list:
    """Drop duplicate (player_id, year) rows from an already-sorted
    list, keeping the first occurrence of each pair. Since callers
    have already applied the leaderboard's ORDER BY, the first
    occurrence is the best-ranked row — exactly what we want to
    surface. Returns up to `limit` deduped rows."""
    seen: set[tuple[int, int]] = set()
    out: list = []
    for r in rows:
        key = (r.player_id, r.year)
        if key in seen:
            continue
        seen.add(key)
        out.append(r)
        if len(out) >= limit:
            break
    return out


def _ranked_unique_seasons(
    *, db, table, column, direction: str,
    year: Optional[int], eligibility: Optional[str],
    league: Optional[str], team: Optional[str],
    min_pa: int, min_ip: float, limit: int,
    year_from: Optional[int] = None,
    year_to: Optional[int] = None,
    exclude=(),
):
    """Run a leaderboard query that's structurally guaranteed to return
    at most one row per (player_id, year).

    Mechanism: an inner SELECT assigns a ROW_NUMBER() partitioned by
    (player_id, year) — ordered so rn=1 is the "best" row per pair
    (highest value for desc stats, lowest for asc stats, PA/IP as a
    secondary tiebreaker to prefer the most complete stat row). The
    outer SELECT filters to rn=1, sorts by the actual stat, and takes
    the top `limit`.

    This is the SQL-level fortress: even if the underlying table still
    carries (player_id, year) duplicates from a pre-PK ingest, the
    response can never repeat a player's same season — the database
    itself enforces "one per pair" before ranking. The defensive
    Python-side `_dedupe_rows_by_player_year` runs after as a final
    safety net (cost: one ~25-element pass), but the CTE alone is
    sufficient.

    Pass `year=None` to skip the per-year filter (all-time mode).
    """
    is_asc = direction == "asc"

    # Partition order — rn=1 should be the row we *want* to keep.
    # Primary: the leaderboard stat itself, in the response sort
    # direction. Secondary: PA / IP descending so a tie on the stat
    # falls to the more-complete (higher-volume) row.
    partition_order = [column.asc() if is_asc else column.desc()]
    if hasattr(table, "PA"):
        partition_order.append(table.PA.desc())
    if hasattr(table, "IP"):
        partition_order.append(table.IP.desc())

    rn = (
        func.row_number()
        .over(
            partition_by=(table.player_id, table.year),
            order_by=tuple(partition_order),
        )
        .label("rn")
    )

    inner = db.query(table, rn).filter(column.isnot(None))
    if year is not None:
        inner = inner.filter(table.year == year)
    # year_from / year_to are independent of `year` — when season mode
    # is in play (`year` set), the explicit year filter dominates.
    # All-time mode passes year=None and uses the range filters to
    # narrow the eligible seasons.
    if year_from is not None:
        inner = inner.filter(table.year >= year_from)
    if year_to is not None:
        inner = inner.filter(table.year <= year_to)
    if league:
        inner = inner.filter(table.league == league)
    if team:
        clause = _team_filter_clause(table, team)
        if clause is not None:
            inner = inner.filter(clause)
    if exclude:     # traded seasons a filtered board ranks by club instead (club_boards)
        inner = inner.filter(_season_key_not_in(table, exclude))
    if eligibility == "PA":
        inner = inner.filter(table.PA.isnot(None), table.PA >= min_pa)
    elif eligibility == "IP":
        inner = inner.filter(table.IP.isnot(None), table.IP >= min_ip)
    sub = inner.subquery()

    # Aliased table → outer ORM access to the deduped subquery rows.
    # `aliased(table, sub)` makes `T.column_name` resolve to the
    # subquery's column rather than the underlying table's, so the
    # outer ORDER BY hits the dedup-filtered set.
    T = aliased(table, sub)
    outer_col = getattr(T, column.key)
    outer_order = outer_col.asc() if is_asc else outer_col.desc()

    # Fetch a slightly wider window than `limit` so the defensive
    # Python-side dedupe below has headroom on the off-chance the
    # ROW_NUMBER subquery somehow produced a tie that the outer
    # ORDER BY couldn't break deterministically (shouldn't happen,
    # but the cost is one extra `.limit() * 2` rows).
    # Ties fall to player_id (then year), as on every other leaderboard. On the
    # stat alone a tie comes back in whatever order the database picks, and
    # 2026's complete-game board is 21 pitchers at 1.
    rows = (
        db.query(T)
        .filter(sub.c.rn == 1)
        .order_by(outer_order, T.player_id, T.year)
        .limit(max(limit * 2, 50))
        .all()
    )
    return _dedupe_rows_by_player_year(rows, limit)


_WAR_PART = {"WAR": "war", "oWAR": "off", "dWAR": "def"}


def _ranked_war_seasons(*, db, table, year, league, team, limit, year_from=None, year_to=None, part="war",
                        exclude=()):
    """Top single seasons by our WAR (war_source active): [(season row, war)], best first, ties to player_id then
    year. Same filters as _ranked_unique_seasons; the season tables and war_seasons are both one row per
    (player_id, year[, role]), so the join cannot repeat a season (the dedupe below is the same safety net)."""
    v = war_source.part_sql(part).label("war1")
    q = (db.query(table, v)
         .join(_WarSeason, war_source.join_on(table))
         .filter(war_source.part_present_sql(part), ~func.coalesce(table.league, "").in_(war_source.HIDDEN_LEAGUES)))
    if year is not None:
        q = q.filter(table.year == year)
    if year_from is not None:
        q = q.filter(table.year >= year_from)
    if year_to is not None:
        q = q.filter(table.year <= year_to)
    if league:
        q = q.filter(table.league == league)
    if team:
        clause = _team_filter_clause(table, team)
        if clause is not None:
            q = q.filter(clause)
    if exclude:
        q = q.filter(_season_key_not_in(table, exclude))
    got = q.order_by(v.desc(), table.player_id, table.year).limit(max(limit * 2, 50)).all()
    seen, out = set(), []
    for row, war in got:
        if (row.player_id, row.year) in seen:
            continue
        seen.add((row.player_id, row.year)); out.append((row, war))
        if len(out) >= limit:
            break
    return out


def _season_key_not_in(table, keys):
    """WHERE (player_id, year) is not one of `keys`, as ONE number per season (player_id * 10000 + year):
    Postgres hashes a list of plain numbers, but compares (a, b) pairs one by one — 10 s for the
    all-time AL board's 1,279 traded seasons, against well under one for the number list."""
    return (cast(table.player_id, BigInteger) * 10000 + table.year).notin_(
        sorted(int(p) * 10000 + int(y) for p, y in keys))


def _season_row_matches(row, team: Optional[str], league: Optional[str]) -> bool:
    """Whether a season row (a mapping with team / league) passes a board's SQL filter — the
    Python twin of the league filter + _team_filter_clause."""
    if league and row.get("league") != league:
        return False
    if team:
        m = _TEAM_FILTER_MATCHERS.get(team) or {}
        t = row.get("team")
        if not (t in (m.get("codes") or []) or t in (m.get("cities") or [])
                or (t, row.get("league")) in set(m.get("city_league") or [])):
            return False
    return True


def _club_plan(db, *, stat, is_batter, team, league, year_from, year_to):
    """club_boards.plan for a filtered board: (traded season rows to leave out of the SQL, club lines).
    An unfiltered board has nothing to split — it never touches club_boards."""
    if not team and not league:
        return set(), []
    import club_boards
    return club_boards.plan(
        db, "bat" if is_batter else "pit", stat=stat, team=team, league=league,
        year_from=year_from, year_to=year_to, matchers=_TEAM_FILTER_MATCHERS,
        season_matches=lambda r: _season_row_matches(r, team, league))


def _merge_club_lines(ranked, lines, *, stat, is_batter, direction, eligibility, min_pa, min_ip, limit):
    """The SQL's top seasons plus the qualifying club lines, re-ranked: [(season row | None, value, line | None)]
    best first, ties to player_id then year (as everywhere)."""
    import club_boards
    role = "bat" if is_batter else "pit"
    merged = [(row, val, None) for row, val in ranked]
    for ln in lines:
        if not club_boards.qualifies(ln, role, eligibility, min_pa, min_ip):
            continue
        v = club_boards.value(ln, role, stat)
        if v is not None:
            merged.append((None, v, ln))

    def key(e):
        pid, yr = (e[0].player_id, e[0].year) if e[0] is not None else (e[2]["player_id"], e[2]["year"])
        return (pid, yr)
    merged.sort(key=key)
    merged.sort(key=lambda e: float(e[1]), reverse=(direction != "asc"))
    return merged[:limit]


def _ranked_leader_rows(db, merged, is_batter):
    """Leader dicts for merged entries — a club line shows its club."""
    leaders = []
    for rank, (season_row, value, line) in enumerate(merged, start=1):
        pid = season_row.player_id if season_row is not None else line["player_id"]
        player_row = _resolve_player_row(db, pid, is_batter)
        if player_row is None:
            continue
        team, lg = (season_row.team, season_row.league) if season_row is not None else (line["team"], line["league"])
        leaders.append({
            "rank":   rank,
            "value":  value,
            "year":   season_row.year if season_row is not None else line["year"],
            "player": _player_payload(
                player_row, db,
                current_team=team,
                team_code=_resolve_team_code(team, lg),
                is_pitcher=not is_batter,
            ),
        })
    return leaders


def _leaderboard_season(
    stat: str, year: int, is_batter: bool, limit: int,
    league: Optional[str], team: Optional[str],
) -> dict:
    """Top single-season performances for a specific year. The mode the
    leaderboard endpoint has always served — extracted here so the
    three-mode dispatcher can call it as one branch."""
    table = _PlayerSeason if is_batter else _PitcherSeason
    catalog = _LEADERBOARD_BATTING if is_batter else _LEADERBOARD_PITCHING
    column_name, direction, eligibility = catalog[stat]
    column = getattr(table, column_name)

    with connection.get_session() as db:
        # Proper pro-rated qualifier for EVERY scope (league-wide or a
        # single team). Rate stats (eligibility "PA"/"IP") get the real
        # threshold so a team AVG board needs ~502 qualifying PA *with
        # that team* — `_ranked_unique_seasons` applies the PA/IP filter
        # to the team-filtered season rows, so the count is the player's
        # season PA on the row tagged with this franchise. Counting stats
        # (eligibility None) ignore this value entirely.
        min_pa, min_ip = _qualifier_thresholds(db, year)
        # A traded season on a team / league board: ranked by club, never whole (club_boards).
        drop, lines = _club_plan(db, stat=stat, is_batter=is_batter, team=team, league=league,
                                 year_from=year, year_to=year)

        if stat in _WAR_PART and war_source.active_version():
            ranked = _ranked_war_seasons(db=db, table=table, year=year, league=league, team=team, limit=limit,
                                         part=_WAR_PART[stat], exclude=drop)
        else:
            rows = _ranked_unique_seasons(
                db=db, table=table, column=column, direction=direction,
                year=year, eligibility=eligibility,
                league=league, team=team,
                min_pa=min_pa, min_ip=min_ip, limit=limit, exclude=drop,
            )
            ranked = [(r, getattr(r, column_name)) for r in rows]

        merged = _merge_club_lines(ranked, lines, stat=stat, is_batter=is_batter, direction=direction,
                                   eligibility=eligibility, min_pa=min_pa, min_ip=min_ip, limit=limit)
        leaders = _ranked_leader_rows(db, merged, is_batter)

    return {
        "stat":        stat,
        "mode":        "season",
        "year":        year,
        "player_type": "batter" if is_batter else "pitcher",
        "league":      league,
        "team":        team,
        "min_pa":      min_pa,
        "min_ip":      min_ip,
        "leaders":     leaders,
    }


def _leaderboard_all_time(
    stat: str, is_batter: bool, limit: int,
    league: Optional[str], team: Optional[str],
    year_from: Optional[int] = None,
    year_to: Optional[int] = None,
) -> dict:
    """Top single-season performances across every year on record. Same
    shape as the season query but with the year filter dropped. Rate
    stats use the flat modern-season qualifier (502 PA / 162 IP) — we
    don't pro-rate per-year schedules because pre-1961 leaders cleared
    that bar anyway and modeling deadball-era schedules adds complexity
    without changing the produced list."""
    table = _PlayerSeason if is_batter else _PitcherSeason
    catalog = _LEADERBOARD_BATTING if is_batter else _LEADERBOARD_PITCHING
    column_name, direction, eligibility = catalog[stat]
    column = getattr(table, column_name)

    # Same flat all-time qualifier for league-wide AND team scope. Rate
    # stats (eligibility "PA"/"IP") need 502 PA / 162 IP — applied to the
    # team-filtered season rows, so a franchise rate board surfaces real
    # qualified seasons, not an 11-PA fluke. Counting stats (eligibility
    # None) ignore these values.
    min_pa = _ALL_TIME_MIN_PA
    min_ip = _ALL_TIME_MIN_IP

    with connection.get_session() as db:
        drop, lines = _club_plan(db, stat=stat, is_batter=is_batter, team=team, league=league,
                                 year_from=year_from, year_to=year_to)
        if stat in _WAR_PART and war_source.active_version():
            ranked = _ranked_war_seasons(db=db, table=table, year=None, league=league, team=team, limit=limit,
                                         year_from=year_from, year_to=year_to, part=_WAR_PART[stat],
                                         exclude=drop)
        else:
            rows = _ranked_unique_seasons(
                db=db, table=table, column=column, direction=direction,
                year=None, eligibility=eligibility,
                league=league, team=team,
                min_pa=min_pa, min_ip=min_ip, limit=limit,
                year_from=year_from, year_to=year_to, exclude=drop,
            )
            ranked = [(r, getattr(r, column_name)) for r in rows]

        merged = _merge_club_lines(ranked, lines, stat=stat, is_batter=is_batter, direction=direction,
                                   eligibility=eligibility, min_pa=min_pa, min_ip=min_ip, limit=limit)
        leaders = _ranked_leader_rows(db, merged, is_batter)

    return {
        "stat":        stat,
        "mode":        "all_time",
        "year":        None,
        "year_from":   year_from,
        "year_to":     year_to,
        "player_type": "batter" if is_batter else "pitcher",
        "league":      league,
        "team":        team,
        "min_pa":      min_pa,
        "min_ip":      min_ip,
        "leaders":     leaders,
    }


# Career rate stats — these compute from aggregated counting stats
# instead of pulling a season column. Set per role so the dispatcher
# knows when to apply the career PA/IP qualifier.
_CAREER_BATTING_RATE_STATS  = {"AVG", "OBP", "SLG", "OPS", "OPS+", "wOBA", "K%", "BB%", "ISO"}
_CAREER_PITCHING_RATE_STATS = {"ERA", "ERA+", "WHIP", "FIP", "SO/9", "BB/9"}
# OPS+ / ERA+ are the player page's career figures: season values averaged by PA
# (OPS+) or by earned runs (ERA+), and unknown for a career with a season that
# has none (see `_batting_career_totals` / `_pitching_career_totals`).


def _plus_career_columns(table, plus, weight, active):
    """(weighted sum, weight sum, 1 if a season's figure is missing) for a career OPS+ / ERA+."""
    known = and_(plus.isnot(None), weight > 0)
    missing = and_(plus.is_(None), active, func.coalesce(table.league, "").notin_(_NO_PLUS_LEAGUES))
    return (func.sum(case((known, plus * weight), else_=0)).label("plus_num"),
            func.sum(case((known, weight), else_=0)).label("plus_den"),
            func.max(case((missing, 1), else_=0)).label("plus_unknown"))


# Career leaderboard cache. The career aggregation is the most
# expensive query in the app — GROUP BY player_id across hundreds of
# thousands of season rows runs ~500ms per stat, and the result only
# moves after a nightly update. A simple in-memory dict keyed by the
# full parameter tuple wins back that latency for everyone except the
# first caller in each TTL window.
#
# Thread safety: relying on the GIL alone. Setting a dict key is a
# single bytecode op in CPython, so the worst-case race is two
# concurrent misses recomputing the same result and one overwriting
# the other on insert — harmless. Skipping a lock keeps the hot path
# free of contention overhead.
_CAREER_CACHE_TTL_SECONDS = 60 * 60  # 1 hour — aligns with the nightly job cadence.
_career_cache: dict[tuple, tuple[float, dict]] = {}


def _cached_leaderboard_career(
    *,
    stat: str, is_batter: bool, limit: int,
    league: Optional[str], team: Optional[str],
    year_from: Optional[int] = None,
    year_to: Optional[int] = None,
) -> dict:
    """Memoizing wrapper around `_leaderboard_career`. Returns a cached
    result when one is still fresh; otherwise computes, caches, and
    returns the live result."""
    key = (
        stat,
        is_batter,
        limit,
        league,
        team,
        year_from,
        year_to,
    )
    now = time.time()
    cached = _career_cache.get(key)
    if cached is not None:
        ts, value = cached
        if now - ts < _CAREER_CACHE_TTL_SECONDS:
            return value
    # Cache miss or expired — recompute. Concurrent misses may
    # duplicate work; that's acceptable vs. introducing per-key
    # locks for what's a once-an-hour cold path per (stat, scope).
    result = _leaderboard_career(
        stat=stat, is_batter=is_batter, limit=limit,
        league=league, team=team,
        year_from=year_from, year_to=year_to,
    )
    _career_cache[key] = (now, result)
    return result


def _career_sum_known(table, col):
    """SUM(col) over a player's seasons — or NULL when his CURRENT season's
    value is unknown. Phase 4b leaves a current-season PA/HBP/SF/IBB NULL only
    when a game he played in has it unknown (the activity rule); summing past
    it would give a silently short career total. A NULL in a PAST season is
    "not recorded" (SF before 1954, say), which careers have always read as 0,
    so those still sum as before. Portable SQL (no Postgres-only bool_or)."""
    played = table.H.isnot(None) if table is _PlayerSeason else table.IP.isnot(None)
    unknown = func.max(case((and_(table.year >= display_season(), played, col.is_(None)), 1), else_=0))
    return case((unknown == 1, None), else_=func.sum(col))


def _career_war_known(table, col):
    """SUM(col) of a WAR column over a player's seasons, or NULL by the
    WAR_LAST_STORED_SEASON rule: a season after it with games and no WAR."""
    unknown = func.max(case((and_(table.year > WAR_LAST_STORED_SEASON,
                                  func.coalesce(table.G, 0) > 0, col.is_(None)), 1), else_=0))
    return case((unknown == 1, None), else_=func.sum(col))


def _leaderboard_career(
    stat: str, is_batter: bool, limit: int,
    league: Optional[str], team: Optional[str],
    year_from: Optional[int] = None,
    year_to: Optional[int] = None,
) -> dict:
    """Top career totals per player. Counting stats are SUM; rate stats
    derive from career sums of their components (career AVG =
    SUM(H)/SUM(AB), career ERA = SUM(ER)*9/SUM(IP), …). Players need at
    least 1000 PA (batters) or 500 IP (pitchers) to be eligible for
    rate-stat boards — keeps the lists meaningful without excluding
    short-career stars.

    `league` and `team` filter at the season-row level before
    aggregation: career-mode-with-league = "career stats among AL
    seasons only," which mirrors the season-mode filter semantics."""
    # Career mode only borrows the sort direction from the season
    # catalog — value formulas live in _career_value, and rate-stat
    # eligibility uses the career floor (1000 PA / 500 IP) rather than
    # the per-season catalog's PA / IP rule.
    catalog = _LEADERBOARD_BATTING if is_batter else _LEADERBOARD_PITCHING
    direction = catalog[stat][1]

    rate_stats = _CAREER_BATTING_RATE_STATS if is_batter else _CAREER_PITCHING_RATE_STATS
    is_rate = stat in rate_stats

    table = _PlayerSeason if is_batter else _PitcherSeason
    min_pa = _CAREER_MIN_PA
    min_ip = _CAREER_MIN_IP

    with connection.get_session() as db:
        # One aggregate row per player — every column we might need to
        # compute any supported career stat. Counting stats read off
        # the matching aggregate; rate stats build on multiple ones.
        if is_batter:
            agg_columns = [
                _PlayerSeason.player_id.label("player_id"),
                (war_source.career_sum_sql(_PlayerSeason) if war_source.active_version()
                 else _career_war_known(_PlayerSeason, _PlayerSeason.WAR)).label("WAR"),
                (war_source.career_sum_sql(_PlayerSeason, "off") if war_source.active_version()
                 else _career_war_known(_PlayerSeason, _PlayerSeason.WAR_off)).label("oWAR"),
                (war_source.career_sum_sql(_PlayerSeason, "def") if war_source.active_version()
                 else _career_war_known(_PlayerSeason, _PlayerSeason.WAR_def)).label("dWAR"),
                func.sum(_PlayerSeason.HR).label("HR"),
                func.sum(_PlayerSeason.RBI).label("RBI"),
                func.sum(_PlayerSeason.H).label("H"),
                func.sum(_PlayerSeason.R).label("R"),
                func.sum(_PlayerSeason.SB).label("SB"),
                func.sum(_PlayerSeason.BB).label("BB"),
                func.sum(_PlayerSeason.SO).label("SO"),
                _career_sum_known(_PlayerSeason, _PlayerSeason.PA).label("PA"),
                func.sum(_PlayerSeason.AB).label("AB"),
                func.sum(_PlayerSeason.doubles).label("doubles"),
                func.sum(_PlayerSeason.triples).label("triples"),
                _career_sum_known(_PlayerSeason, _PlayerSeason.HBP).label("HBP"),
                _career_sum_known(_PlayerSeason, _PlayerSeason.SF).label("SF"),
                _career_sum_known(_PlayerSeason, _PlayerSeason.IBB).label("IBB"),   # for career wOBA (uBB = BB - IBB)
                # max(year) gives us the player's most-recent season —
                # used downstream to surface a "current team" label.
                func.max(_PlayerSeason.year).label("last_year"),
                # Strikeouts nobody recorded (parts of 1871-1912): no career K%.
                func.max(case((and_(_PlayerSeason.SO.is_(None), _PlayerSeason.PA > 0), 1), else_=0)).label("so_unknown"),
                *_plus_career_columns(_PlayerSeason, _PlayerSeason.OPS_plus, _PlayerSeason.PA, _PlayerSeason.AB > 0),
            ]
        else:
            agg_columns = [
                _PitcherSeason.player_id.label("player_id"),
                (war_source.career_sum_sql(_PitcherSeason) if war_source.active_version()
                 else _career_war_known(_PitcherSeason, _PitcherSeason.WAR)).label("WAR"),
                func.sum(_PitcherSeason.SO).label("SO"),
                func.sum(_PitcherSeason.W).label("W"),
                func.sum(_PitcherSeason.SV).label("SV"),
                func.sum(_PitcherSeason.IP).label("IP"),
                func.sum(_PitcherSeason.H).label("H"),
                func.sum(_PitcherSeason.BB).label("BB"),
                func.sum(_PitcherSeason.HR).label("HR"),
                func.sum(_PitcherSeason.CG).label("CG"),
                func.sum(_PitcherSeason.SHO).label("SHO"),
                func.sum(_PitcherSeason.ER).label("ER"),
                _career_sum_known(_PitcherSeason, _PitcherSeason.HBP).label("HBP"),   # for career FIP
                func.max(_PitcherSeason.year).label("last_year"),
                *_plus_career_columns(_PitcherSeason, _PitcherSeason.ERA_plus, _PitcherSeason.ER,
                                      and_(_PitcherSeason.IP > 0, _PitcherSeason.ER > 0)),
            ]

        # A traded season on a team / league board counts only its clubs inside the filter (club_boards).
        drop, lines = _club_plan(db, stat=stat, is_batter=is_batter, team=team, league=league,
                                 year_from=year_from, year_to=year_to)

        agg_q = db.query(*agg_columns).select_from(table)
        if war_source.active_version():                  # 1:1 outer join: every other sum is unchanged
            agg_q = agg_q.outerjoin(_WarSeason, war_source.join_on(table))
        agg_q = agg_q.group_by(table.player_id)
        if drop:
            agg_q = agg_q.filter(_season_key_not_in(table, drop))
        if league:
            agg_q = agg_q.filter(table.league == league)
        if team:
            clause = _team_filter_clause(table, team)
            if clause is not None:
                agg_q = agg_q.filter(clause)
        # year_from / year_to filter the source season rows *before*
        # the GROUP BY — so "career HR leaders 1990–1999" sums HR
        # only across each player's 1990s seasons, not their whole
        # career.
        if year_from is not None:
            agg_q = agg_q.filter(table.year >= year_from)
        if year_to is not None:
            agg_q = agg_q.filter(table.year <= year_to)
        agg_rows = agg_q.all()
        unknown: set = set()
        if lines:
            agg_rows, unknown = _add_club_lines_to_careers(agg_rows, lines, stat=stat, is_batter=is_batter)

        # Compute the requested stat per row, drop ineligible ones,
        # then sort + take top N. Done in Python so the rate formulas
        # stay obvious and we don't need to push them into SQL.
        valued = []
        for r in agg_rows:
            if r.player_id in unknown:
                continue                  # a club line he needs for this stat isn't known
            value = _career_value(r, stat, is_batter)
            if value is None:
                continue
            if is_rate:
                if is_batter:
                    if (r.PA or 0) < min_pa:
                        continue
                else:
                    if float(r.IP or 0) < min_ip:
                        continue
            valued.append((r, value))

        reverse = direction == "desc"
        # Ties fall to player_id, as on every other leaderboard (the sort is
        # stable, reversed or not).
        valued.sort(key=lambda rv: rv[0].player_id)
        valued.sort(key=lambda rv: rv[1], reverse=reverse)
        top = valued[:limit]

        # Build the leader rows. The team label: an active player's latest club; a retired player's main club,
        # the one he played the most games for (`_main_clubs`; in that league, on a league board). A team board
        # keeps the latest club inside the filter, which is the team itself.
        last_years: dict[int, int] = {}
        for t in (_PlayerSeason, _PitcherSeason):
            for pid, y in (db.query(t.player_id, func.max(t.year))
                           .filter(t.player_id.in_([r.player_id for r, _ in top])).group_by(t.player_id)):
                last_years[pid] = max(y or 0, last_years.get(pid, 0))
        main = {} if team else _main_clubs(
            db, [pid for pid, y in last_years.items() if y < display_season()], league=league)
        leaders = []
        for rank, (agg_row, value) in enumerate(top, start=1):
            player_row = _resolve_player_row(db, agg_row.player_id, is_batter)
            if player_row is None:
                continue
            last_team, last_team_league = (getattr(agg_row, "last_club", None) or _last_season_team(
                db, agg_row.player_id, agg_row.last_year, is_batter,
            ))
            team_code = _resolve_team_code(last_team, last_team_league)
            if agg_row.player_id in main:
                last_team = team_code = main[agg_row.player_id]
            leaders.append({
                "rank":   rank,
                "value":  value,
                "year":   None,
                "player": _player_payload(
                    player_row, db,
                    current_team=last_team,
                    team_code=team_code,
                    is_pitcher=not is_batter,
                ),
            })

    return {
        "stat":        stat,
        "mode":        "career",
        "year":        None,
        "year_from":   year_from,
        "year_to":     year_to,
        "player_type": "batter" if is_batter else "pitcher",
        "league":      league,
        "team":        team,
        "min_pa":      min_pa if is_batter else None,
        "min_ip":      min_ip if not is_batter else None,
        "leaders":     leaders,
    }


# The career aggregate's columns and the club-line parts they sum (club_boards; IP in outs there).
_CAREER_LINE_PARTS_BAT = {"HR": "HR", "RBI": "RBI", "H": "H", "R": "R", "SB": "SB", "BB": "BB", "SO": "SO",
                          "PA": "PA", "AB": "AB", "doubles": "doubles", "triples": "triples",
                          "HBP": "HBP", "SF": "SF", "IBB": "IBB"}
_CAREER_LINE_PARTS_PIT = {"SO": "SO", "W": "W", "SV": "SV", "IP": "IP", "H": "H", "BB": "BB", "HR": "HR",
                          "CG": "CG", "SHO": "SHO", "ER": "ER", "HBP": "HBP"}
# What each career stat reads off the aggregate — a club line missing one of these can't count.
_CAREER_NEEDS = {
    "AVG": ("AB", "H"), "OBP": ("AB", "H", "BB", "HBP", "SF"),
    "SLG": ("AB", "H", "doubles", "triples", "HR"), "ISO": ("AB", "H", "doubles", "triples", "HR"),
    "OPS": ("AB", "H", "doubles", "triples", "HR", "BB", "HBP", "SF"),
    "K%": ("PA", "SO"), "BB%": ("PA", "BB"),
    "wOBA": ("AB", "H", "doubles", "triples", "HR", "BB", "IBB", "HBP", "SF"),
    "2B": ("doubles",), "3B": ("triples",),
    "SO/9": ("IP", "SO"), "BB/9": ("IP", "BB"),
    "ERA": ("IP", "ER"), "WHIP": ("IP", "BB", "H"), "FIP": ("IP", "HR", "BB", "HBP", "SO"),
}


def _add_club_lines_to_careers(agg_rows, lines, *, stat, is_batter):
    """Add club lines (traded seasons inside a team / league filter) into the career aggregates.
    Returns (rows, players whose total for `stat` can't be known). A player can come from lines
    alone (every season he had with the club was a traded one). A line whose PA isn't verified adds
    its known plate appearances (AB + BB + HBP + SH + SF) — a floor, fine for the qualifier; a stat
    that needs the exact PA treats him as unknown."""
    import types
    parts_map = _CAREER_LINE_PARTS_BAT if is_batter else _CAREER_LINE_PARTS_PIT
    needs = _CAREER_NEEDS.get(stat, (stat,))
    by_pid = {r.player_id: types.SimpleNamespace(**r._asdict()) for r in agg_rows}
    unknown: set = set()
    for ln in sorted(lines, key=lambda l: l["year"]):
        pid = ln["player_id"]
        ns = by_pid.get(pid)
        if ns is None:
            ns = types.SimpleNamespace(player_id=pid, last_year=None,
                                       **{c: 0 for c in parts_map}, WAR=None, oWAR=None, dWAR=None,
                                       so_unknown=0, plus_num=0, plus_den=0, plus_unknown=0)
            by_pid[pid] = ns
        p = ln["parts"]
        # No club line carries an OPS+ / ERA+, so a career over one can't be known.
        if stat in ("OPS+", "ERA+") or any(p.get(parts_map.get(c, c)) is None for c in needs if c in parts_map):
            unknown.add(pid)
        for col, part in parts_map.items():
            v = p.get(part)
            if col == "PA" and v is None:
                v = ln["pa_floor"]
            if col == "IP" and v is not None:
                v = v / 3.0
            cur = getattr(ns, col, None)
            if v is None:
                continue
            if col == "PA" and cur is None:
                continue                  # his career PA is already unknown (_career_sum_known)
            setattr(ns, col, (cur or 0) + v)
        if ns.last_year is None or ln["year"] >= ns.last_year:
            ns.last_year = ln["year"]
            ns.last_club = (ln["team"], ln["league"])
    return list(by_pid.values()), unknown


def _career_plus_value(agg) -> Optional[float]:
    if agg.plus_unknown or not agg.plus_den:
        return None
    return round(float(agg.plus_num) / float(agg.plus_den), 1)


def _career_value(agg, stat: str, is_batter: bool) -> Optional[float]:
    """Pull or compute the requested career stat from one aggregated
    row. Returns None when the stat can't be computed (missing inputs,
    zero denominators, etc.) so the caller can drop the row."""
    if is_batter:
        if stat == "AVG":
            ab = agg.AB or 0
            return (agg.H or 0) / ab if ab else None
        if stat == "OBP":
            denom = (agg.AB or 0) + (agg.BB or 0) + (agg.HBP or 0) + (agg.SF or 0)
            num   = (agg.H or 0)  + (agg.BB or 0) + (agg.HBP or 0)
            return num / denom if denom else None
        if stat == "SLG":
            ab = agg.AB or 0
            if not ab:
                return None
            tb = ((agg.H or 0)
                  + (agg.doubles or 0)
                  + 2 * (agg.triples or 0)
                  + 3 * (agg.HR or 0))
            return tb / ab
        if stat == "OPS":
            obp = _career_value(agg, "OBP", True)
            slg = _career_value(agg, "SLG", True)
            return (obp + slg) if (obp is not None and slg is not None) else None
        if stat == "ISO":
            slg = _career_value(agg, "SLG", True)
            ba  = _career_value(agg, "AVG", True)
            return (slg - ba) if (slg is not None and ba is not None) else None
        if stat == "OPS+":
            return _career_plus_value(agg)
        if stat == "K%":
            if agg.so_unknown:
                return None
            pa = agg.PA or 0
            return (agg.SO or 0) / pa if pa else None
        if stat == "BB%":
            pa = agg.PA or 0
            return (agg.BB or 0) / pa if pa else None
        if stat == "wOBA":
            ab  = agg.AB or 0
            ubb = (agg.BB or 0) - (agg.IBB or 0)
            hbp = agg.HBP or 0
            sf  = agg.SF or 0
            den = ab + ubb + sf + hbp
            if den <= 0:
                return None
            singles = (agg.H or 0) - (agg.doubles or 0) - (agg.triples or 0) - (agg.HR or 0)
            num = (0.69 * ubb + 0.72 * hbp + 0.89 * singles
                   + 1.27 * (agg.doubles or 0) + 1.62 * (agg.triples or 0)
                   + 2.10 * (agg.HR or 0))
            return num / den
        # Counting stat: pull directly off the aggregated row. The
        # API stat label might not match the aggregate label (e.g.
        # "2B" vs "doubles") — translate here.
        key = {"2B": "doubles", "3B": "triples"}.get(stat, stat)
        raw = getattr(agg, key, None)
        return float(raw) if raw is not None else None

    # Pitcher
    if stat == "ERA+":
        return _career_plus_value(agg)
    if stat in ("SO/9", "BB/9"):
        ip = float(agg.IP or 0)
        return float((agg.SO if stat == "SO/9" else agg.BB) or 0) * 9.0 / ip if ip else None
    if stat == "ERA":
        ip = float(agg.IP or 0)
        return (float(agg.ER or 0) * 9.0) / ip if ip else None
    if stat == "WHIP":
        ip = float(agg.IP or 0)
        return (float((agg.BB or 0) + (agg.H or 0))) / ip if ip else None
    if stat == "FIP":
        ip = float(agg.IP or 0)
        if ip <= 0:
            return None
        return (13 * (agg.HR or 0) + 3 * ((agg.BB or 0) + (agg.HBP or 0))
                - 2 * (agg.SO or 0)) / ip + 3.10
    raw = getattr(agg, stat, None)
    return float(raw) if raw is not None else None


def _resolve_player_row(db, player_id: int, is_batter: bool):
    """Pull the canonical player record by id. Two-way players (Ohtani-
    style) sit in both `players` and `pitchers`; fall back to the other
    table so the row is never anonymous regardless of which leaderboard
    surfaced them."""
    primary = crud.get_player if is_batter else crud.get_pitcher
    fallback = crud.get_pitcher if is_batter else crud.get_player
    row = primary(db, player_id)
    if row is None:
        row = fallback(db, player_id)
    return row


def _last_season_team(db, player_id: int, last_year: Optional[int], is_batter: bool):
    """Return (team, league) for the player's most-recent season in the
    same role table the aggregate came from. Both values may be None
    when the season row is missing — caller treats that as 'team
    unknown' and the iOS row falls back to omitting the team line."""
    if last_year is None:
        return None, None
    table = _PlayerSeason if is_batter else _PitcherSeason
    row = (
        db.query(table.team, table.league)
        .filter(table.player_id == player_id, table.year == last_year)
        .first()
    )
    if row is None:
        return None, None
    return row[0], row[1]


def _player_payload(player_row, db, *, current_team, team_code, is_pitcher) -> dict:
    """Common PlayerSearchResult-shaped block for leaderboard rows.
    Centralized here so the three mode helpers can't drift in what
    they ship to the client."""
    return {
        "player_id":       player_row.player_id,
        "name":            player_row.name,
        "bbref_id":        player_row.bbref_id,
        "retro_id":        player_row.retro_id,
        "mlb_debut":       player_row.mlb_debut,
        "mlb_last_season": player_row.mlb_last_season,
        "current_team":    current_team,
        "team_code":       team_code,
        "is_pitcher":      is_pitcher,
        **_bio_dict(player_row, db),
    }


# ---------------------------------------------------------------------------
# Current-season pitcher row (nightly_update only). Historical seasons are
# loaded from Lahman.
# ---------------------------------------------------------------------------

def _build_pitcher_season_entry(
    player_id: int,
    year: int,
    mlb_api_stats: Optional[dict] = None,
) -> dict:
    """Build a pitcher_seasons row for the current season from the stats
    source's season line (BDL, via `mlb_api_stats`) — W, L, G, GS, SV, IP,
    H, R, ER, HR, BB, IBB, SO, HBP, BK, WP, ERA, WHIP, FIP, K/9, plus BB/9
    and HR/9 derived from them.

    Never WAR or the WAR-derived columns (ERA+, WAA, runs above average /
    replacement): those are stored values, kept as they are and never
    refreshed. The upsert is column-additive, so leaving them out keeps them.
    """
    # Start with year only — team / league are omitted so the upsert
    # preserves whatever team Phase 5 wrote previously instead of NULLing it.
    entry: dict = {"year": year, "source": "bdl"}   # a new row is labelled, never NULL

    # Stats-source override — current-season only. The override
    # dict can come from BDL (`_fetch_bdl_pitcher_stats` — primary
    # now that the bdl_id mapping is populated) or from the MLB
    # Stats API helper (still used as a fallback for rows missing
    # a bdl_id). Both helpers normalize to the same key shape, so
    # the consumer here doesn't care which fed it.
    #
    # Iterate so None values from the source don't clobber stored
    # values. BDL ships FIP under `fielding_fip` which the fetch helper
    # already lifts into the `FIP` key — that's why we accept FIP / K_per9
    # directly from the override.
    if mlb_api_stats:
        for key in ("G", "GS", "W", "L", "SV", "IP",
                    "H", "R", "ER", "HR",
                    "BB", "IBB", "SO", "HBP", "BK", "WP",
                    "ERA", "WHIP", "FIP", "K_per9"):
            value = mlb_api_stats.get(key)
            if value is not None:
                entry[key] = value
        # Recompute BB/9 and HR/9 from the override counts when IP
        # is non-zero — BDL only ships K/9, so the other per-9 rates
        # need on-the-fly derivation. If the override didn't carry
        # FIP either (MLB Stats API path), reconstruct it from the
        # FIP-component fields.
        ip_dec = mlb_api_stats.get("IP") or 0.0
        if ip_dec:
            so  = mlb_api_stats.get("SO") or 0
            bb  = mlb_api_stats.get("BB") or 0
            hr  = mlb_api_stats.get("HR") or 0
            hbp = mlb_api_stats.get("HBP")
            if "K_per9" not in entry:
                entry["K_per9"] = round(so * 9 / ip_dec, 2)
            entry["BB_per9"] = round(bb * 9 / ip_dec, 2)
            entry["HR_per9"] = round(hr * 9 / ip_dec, 2)
            # Only with a known HBP. BDL's season line has none, so the nightly's
            # FIP comes from `recalculate_pitching_fip`, after the game logs fill HBP.
            if "FIP" not in entry and hbp is not None:
                entry["FIP"] = _fip(hr, bb, hbp, so, ip_dec)

    return entry


# ---------------------------------------------------------------------------
# Hot/cold "heat" — last-N-game form vs season baseline
# ---------------------------------------------------------------------------
# Each active player's recent window (last 15 games for hitters / relievers,
# last 5 starts for starters) is compared to their stored season rate. The
# signed `heat_score` is the percentage above/below baseline; `heat_tier`
# buckets it. Guardrails (sample size, recency, valid baseline) gate out
# noisy or stale ratings — those return (None, None) and clear the columns.

# Most-recent game must be within this many days of today, else the rating
# is considered stale (player on the IL, slumped out of the window, etc.).
_HEAT_RECENCY_DAYS = 10

# The raw heat score blends two signals: the player's recent window vs their
# OWN season baseline ("trend"), and the same window vs the LEAGUE average
# ("absolute"). Trend alone makes elite players sustaining elite production
# read neutral and rewards mediocre players on lucky streaks; the absolute
# term anchors both to league context. We lean toward ABSOLUTE (0.65) so the
# rating is grounded in genuine quality vs a fixed standard (like ERA+/OPS+
# are league-normalized) rather than mere movement off a noisy personal mean
# — a bad player being less-bad shouldn't read "hot", and an elite player
# regressing toward their own elite mean shouldn't read "cold". Trend keeps a
# meaningful 0.35 share for momentum. Shared by batter AND pitcher heat. The
# two must sum to 1.0 to keep the blend normalized.
TREND_WEIGHT = 0.35
ABSOLUTE_WEIGHT = 0.65

# Pitcher component weights for the ERA / WHIP / FIP blend. FIP gets the
# largest single share — built on K/BB/HR, it's the most stable signal of
# true performance over a small window and best separates a genuinely-good
# stretch from ERA noise / sequencing luck. Results still drive 60% (ERA +
# WHIP). Tune later (we may push FIP toward 0.5). These apply only when a
# valid season FIP exists; the FIP-missing path falls back to a 50/50
# ERA/WHIP split. Must sum to 1.0.
PITCH_ERA_WEIGHT  = 0.3
PITCH_WHIP_WEIGHT = 0.3
PITCH_FIP_WEIGHT  = 0.4

# League-average fallbacks for the absolute term when too few qualified
# players exist to compute live averages (early season / sparse data).
_HEAT_FALLBACK_OPS   = 0.715
_HEAT_FALLBACK_ERA   = 4.10
_HEAT_FALLBACK_WHIP  = 1.30
_HEAT_FALLBACK_FIP   = 4.10
_HEAT_FALLBACK_WOBA  = 0.320
_HEAT_FALLBACK_K_PCT = 0.22
# Need at least this many qualified samples before trusting a live average.
_HEAT_MIN_LEAGUE_SAMPLES = 20

# Hitter heat: wOBA-based offense + K-rate trend + a small positive-only
# baserunning nudge. wOBA linear weights (run value per outcome) — static
# FanGraphs-style coefficients; tune as a group.
WOBA_UBB = 0.69   # unintentional walk
WOBA_HBP = 0.72
WOBA_1B  = 0.89
WOBA_2B  = 1.27
WOBA_3B  = 1.62
WOBA_HR  = 2.10

# Blend of the two hitter components (must sum to 1.0). wOBA carries the bulk;
# the K-rate trend is a contact tiebreaker. The baserunning bonus is ADDITIVE
# on top of this blend (not part of the split), so it can only nudge upward.
HITTER_WOBA_WEIGHT  = 0.80
HITTER_KRATE_WEIGHT = 0.20

# Baserunning nudge: net steals (SB - CS, floored at 0) × scale, capped. A
# strong stretch (~5 net steals in 15 games) approaches the cap. Never
# negative — a non-runner gets 0; getting caught only erodes toward 0.
BASERUNNING_SCALE = 0.006
BASERUNNING_CAP   = 0.03


def _woba(ab: int, h: int, doubles: int, triples: int, hr: int,
          bb: int, ibb: int, hbp: int, sf: int) -> Optional[float]:
    """wOBA from box-score components (FanGraphs linear weights). Returns
    None on a non-positive denominator (no real plate appearances)."""
    one_b = h - doubles - triples - hr
    ubb = bb - ibb
    denom = ab + ubb + sf + hbp   # AB + (BB - IBB) + SF + HBP
    if denom <= 0:
        return None
    num = (WOBA_UBB * ubb + WOBA_HBP * hbp + WOBA_1B * one_b
           + WOBA_2B * doubles + WOBA_3B * triples + WOBA_HR * hr)
    return num / denom


def _compute_league_heat_baselines(db, current_year: int) -> dict:
    """League-average rate baselines for the absolute (vs-league) half of the
    heat blend, derived from this season's qualified rows (hitters PA ≥ 100,
    pitchers IP ≥ 20). Falls back to fixed constants when fewer than
    `_HEAT_MIN_LEAGUE_SAMPLES` qualify so the absolute term never divides by a
    noisy small-sample mean."""
    hitter_rows = [
        s for s in db.query(_PlayerSeason).filter(_PlayerSeason.year == current_year).all()
        if (s.PA or 0) >= 100
    ]
    hitter_ops = [s.OPS for s in hitter_rows if s.OPS and s.OPS > 0]
    woba_vals: list[float] = []
    k_pct_vals: list[float] = []
    for s in hitter_rows:
        w = _woba(s.AB or 0, s.H or 0, s.doubles or 0, s.triples or 0,
                  s.HR or 0, s.BB or 0, s.IBB or 0, s.HBP or 0, s.SF or 0)
        if w is not None and w > 0:
            woba_vals.append(w)
        pa = s.PA or 0
        if pa > 0:
            k_pct_vals.append((s.SO or 0) / pa)

    pitch_rows = [
        s for s in db.query(_PitcherSeason).filter(_PitcherSeason.year == current_year).all()
        if (s.IP or 0) >= 20
    ]
    era_vals  = [s.ERA  for s in pitch_rows if s.ERA  and s.ERA  > 0]
    whip_vals = [s.WHIP for s in pitch_rows if s.WHIP and s.WHIP > 0]
    fip_vals  = [s.FIP  for s in pitch_rows if s.FIP  and s.FIP  > 0]

    def _avg(vals: list, fallback: float) -> float:
        return (sum(vals) / len(vals)) if len(vals) >= _HEAT_MIN_LEAGUE_SAMPLES else fallback

    return {
        "ops":   _avg(hitter_ops, _HEAT_FALLBACK_OPS),
        "woba":  _avg(woba_vals,  _HEAT_FALLBACK_WOBA),
        "k_pct": _avg(k_pct_vals, _HEAT_FALLBACK_K_PCT),
        "era":   _avg(era_vals,   _HEAT_FALLBACK_ERA),
        "whip":  _avg(whip_vals,  _HEAT_FALLBACK_WHIP),
        "fip":   _avg(fip_vals,   _HEAT_FALLBACK_FIP),
    }


def compress_heat(raw: float) -> float:
    """tanh compression on the raw (signed pct-vs-baseline) score: keeps the
    normal range intuitive while taming blow-ups. raw ±0.20 → ~±0.19,
    raw ±0.70 → ~±0.29; asymptotes at ±0.32."""
    return math.tanh(raw / 0.28) * 0.32


# Tier cutoffs on the COMPRESSED heat scale (compress_heat asymptotes at
# ±0.32). red_hot / ice_cold are deliberately exclusive — the 0.25–0.32 band
# is narrow, so only genuinely dominant/dreadful stretches qualify (a good-
# but-not-overpowering run lands in hot, not red_hot). Tune here.
RED_HOT_THRESHOLD  = 0.25
HOT_THRESHOLD      = 0.08
COLD_THRESHOLD     = -0.08
ICE_COLD_THRESHOLD = -0.25


def heat_tier_for(score: Optional[float]) -> Optional[str]:
    """Bucket a COMPRESSED heat score into a tier label (None passes through).
    Thresholds operate on the compressed scale (asymptote ±0.32)."""
    if score is None:
        return None
    if score >= RED_HOT_THRESHOLD:
        return "red_hot"
    if score >= HOT_THRESHOLD:
        return "hot"
    if score <= ICE_COLD_THRESHOLD:
        return "ice_cold"
    if score <= COLD_THRESHOLD:
        return "cold"
    return "neutral"


def _season_row(seasons: list, year: int):
    """The season row matching `year` from a player's seasons list, or None."""
    for s in seasons:
        if getattr(s, "year", None) == year:
            return s
    return None


def _heat_recent(logs: list) -> bool:
    """True when the most-recent game (logs are game_date-desc) is within
    `_HEAT_RECENCY_DAYS` of today. False on missing dates."""
    if not logs:
        return False
    most_recent = getattr(logs[0], "game_date", None)
    if most_recent is None:
        return False
    if isinstance(most_recent, datetime.datetime):
        most_recent = most_recent.date()
    return (datetime.date.today() - most_recent).days <= _HEAT_RECENCY_DAYS


def compute_player_heat(
    db, player_id: int, is_pitcher: bool, current_year: int,
    league_avgs: Optional[dict] = None,
) -> tuple[Optional[float], Optional[str], Optional[str]]:
    """Compute `(heat_score, heat_tier, heat_role)` for one player. Returns
    (None, None, None) when the sample-size / recency / baseline guardrails
    aren't met. `heat_role` is "SP"/"RP" for a scored pitcher and None for
    batters (and for any unscored player).

    `league_avgs` supplies the league-average baselines for the absolute
    (vs-league) half of the blend; when omitted (e.g. the single-player debug
    path) they're computed on demand so the score still reflects league
    context. The full scan passes them in once to avoid re-querying."""
    if league_avgs is None:
        league_avgs = _compute_league_heat_baselines(db, current_year)
    if is_pitcher:
        return _compute_pitcher_heat(db, player_id, current_year, league_avgs)
    return _compute_batter_heat(db, player_id, current_year, league_avgs)


def _compute_batter_heat(
    db, player_id: int, current_year: int, league_avgs: dict,
) -> tuple[Optional[float], Optional[str], Optional[str]]:
    logs = crud.get_batting_gamelogs(db, player_id, season=current_year, last_n=15,
                                     batted_only=True)
    if len(logs) < 10 or not _heat_recent(logs):
        return (None, None, None)

    def total(attr: str) -> int:
        return sum((getattr(g, attr) or 0) for g in logs)

    # ⚠️ ACTIVITY RULE: an unknown PA/2B/3B/IBB/HBP/SF/SB/CS on a game in the
    # window (with AB or BB) would skew wOBA, K% and the PA gate — no reading.
    if any(((g.AB or 0) > 0 or (g.BB or 0) > 0)
           and any(getattr(g, a) is None for a in ("PA", "doubles", "triples", "IBB", "HBP", "SF", "SB", "CS"))
           for g in logs):
        return (None, None, None)

    pa = total("PA")
    if pa < 30:
        return (None, None, None)

    ab, h, bb, ibb, hbp, sf = (total("AB"), total("H"), total("BB"),
                               total("IBB"), total("HBP"), total("SF"))
    dbl, trp, hr = total("doubles"), total("triples"), total("HR")
    so, sb, cs = total("SO"), total("SB"), total("CS")

    window_woba = _woba(ab, h, dbl, trp, hr, bb, ibb, hbp, sf)
    if window_woba is None or window_woba <= 0:
        return (None, None, None)

    season = _season_row(crud.get_player_seasons(db, player_id), current_year)
    if season is None:
        return (None, None, None)
    if (season.PA or 0) < 100:
        return (None, None, None)
    season_woba = _woba(
        season.AB or 0, season.H or 0, season.doubles or 0, season.triples or 0,
        season.HR or 0, season.BB or 0, season.IBB or 0, season.HBP or 0, season.SF or 0,
    )
    if not season_woba or season_woba <= 0:
        return (None, None, None)

    # wOBA component: window vs own baseline (trend) + vs league (absolute),
    # 35/65. Higher wOBA is better, so both terms are (window - ref)/ref.
    league_woba = league_avgs.get("woba") or _HEAT_FALLBACK_WOBA
    woba_trend = (window_woba - season_woba) / season_woba
    woba_absolute = (window_woba - league_woba) / league_woba if league_woba > 0 else 0.0
    woba_component = TREND_WEIGHT * woba_trend + ABSOLUTE_WEIGHT * woba_absolute

    # K-rate component: LOWER K% is better, so the direction flips — positive
    # means striking out less than the reference. Guard zero denominators.
    window_k_pct = so / pa if pa > 0 else 0.0
    season_pa = season.PA or 0
    season_k_pct = (season.SO or 0) / season_pa if season_pa > 0 else 0.0
    league_k_pct = league_avgs.get("k_pct") or _HEAT_FALLBACK_K_PCT
    k_trend = (season_k_pct - window_k_pct) / season_k_pct if season_k_pct > 0 else 0.0
    k_absolute = (league_k_pct - window_k_pct) / league_k_pct if league_k_pct > 0 else 0.0
    k_component = TREND_WEIGHT * k_trend + ABSOLUTE_WEIGHT * k_absolute

    # Baserunning: positive-only net-steals nudge, ADDITIVE on top of the
    # weighted blend (can only push the rating up).
    net_sb = max(0, sb - cs)
    baserunning_bonus = min(net_sb * BASERUNNING_SCALE, BASERUNNING_CAP)

    raw = (HITTER_WOBA_WEIGHT * woba_component
           + HITTER_KRATE_WEIGHT * k_component
           + baserunning_bonus)
    score = compress_heat(raw)
    return (score, heat_tier_for(score), None)


def _compute_pitcher_heat(
    db, player_id: int, current_year: int, league_avgs: dict,
) -> tuple[Optional[float], Optional[str], Optional[str]]:
    season = _season_row(crud.get_pitcher_seasons(db, player_id), current_year)
    if season is None:
        return (None, None, None)

    # Starter vs reliever from the season GS/G ratio — drives the window
    # size and the (looser) reliever guardrails. SP window is the last 5
    # starts (~30 IP): recent enough to read as "current form" while still
    # a meaningful sample. RP stays at the last 15 appearances. `role` is
    # returned so the leaderboard can split starters from relievers.
    g, gs = (season.G or 0), (season.GS or 0)
    is_starter = g > 0 and (gs / g) > 0.5
    role = "SP" if is_starter else "RP"
    last_n = 5 if is_starter else 15
    min_games = 3 if is_starter else 8
    min_ip = 10 if is_starter else 5

    logs = crud.get_pitching_gamelogs(db, player_id, season=current_year, last_n=last_n,
                                      faced_batter_only=True)
    if len(logs) < min_games or not _heat_recent(logs):
        return (None, None, None)

    ip = sum((getattr(gl, "IP", None) or 0.0) for gl in logs)
    if ip < min_ip or ip <= 0:
        return (None, None, None)
    if any(gl.HBP is None for gl in logs):
        return (None, None, None)          # unknown HBP: window FIP can't be known
    er  = sum((gl.ER or 0) for gl in logs)
    h   = sum((gl.H or 0) for gl in logs)
    bb  = sum((gl.BB or 0) for gl in logs)
    hr  = sum((gl.HR or 0) for gl in logs)
    hbp = sum((gl.HBP or 0) for gl in logs)
    so  = sum((gl.SO or 0) for gl in logs)
    window_era = er * 9 / ip
    window_whip = (h + bb) / ip
    window_fip = ((13 * hr) + (3 * (bb + hbp)) - (2 * so)) / ip + 3.10

    if (season.IP or 0) < 20:
        return (None, None, None)
    season_era, season_whip = season.ERA, season.WHIP
    if not season_era or season_era <= 0 or not season_whip or season_whip <= 0:
        return (None, None, None)

    league_avg_era  = league_avgs.get("era")  or _HEAT_FALLBACK_ERA
    league_avg_whip = league_avgs.get("whip") or _HEAT_FALLBACK_WHIP
    league_avg_fip  = league_avgs.get("fip")  or _HEAT_FALLBACK_FIP

    # Each component blends trend (vs own baseline) + absolute (vs league).
    # Lower ERA/WHIP/FIP is better, so the direction flips: positive means
    # the window beats the reference. Guard every divisor.
    def pitch_component(window_val: float, season_val: float, league_avg: float) -> float:
        trend = (season_val - window_val) / season_val if season_val and season_val > 0 else 0.0
        absolute = (league_avg - window_val) / league_avg if league_avg and league_avg > 0 else 0.0
        return TREND_WEIGHT * trend + ABSOLUTE_WEIGHT * absolute

    era_c  = pitch_component(window_era, season_era, league_avg_era)
    whip_c = pitch_component(window_whip, season_whip, league_avg_whip)

    # FIP component when a valid season FIP exists; otherwise fall back to
    # the ERA/WHIP-only blend so a missing FIP never zeroes the rating.
    season_fip = season.FIP
    if season_fip and season_fip > 0:
        fip_c = pitch_component(window_fip, season_fip, league_avg_fip)
        raw = (PITCH_ERA_WEIGHT * era_c
               + PITCH_WHIP_WEIGHT * whip_c
               + PITCH_FIP_WEIGHT * fip_c)
    else:
        raw = 0.5 * era_c + 0.5 * whip_c

    score = compress_heat(raw)
    return (score, heat_tier_for(score), role)


def compute_all_player_heat(db, current_year: int) -> dict:
    """Score every active, BDL-mapped player (one row per side) and stamp
    heat_score / heat_tier / heat_updated. Returns count buckets."""
    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    counts = {"scored": 0, "hot": 0, "cold": 0, "neutral": 0, "skipped": 0}
    now = datetime.datetime.utcnow()

    # League averages anchor the absolute half of every player's blend —
    # computed once here and threaded through, not re-queried per player.
    league_avgs = _compute_league_heat_baselines(db, current_year)

    def _apply(row, is_pitcher: bool) -> None:
        score, tier, role = compute_player_heat(
            db, row.player_id, is_pitcher, current_year, league_avgs,
        )
        row.heat_score = score
        row.heat_tier = tier
        row.heat_updated = now
        # Only the Pitcher model maps heat_role; batters never carry one.
        if is_pitcher:
            row.heat_role = role
        if tier is None:
            counts["skipped"] += 1
        else:
            counts["scored"] += 1
            if tier in ("red_hot", "hot"):
                counts["hot"] += 1
            elif tier in ("ice_cold", "cold"):
                counts["cold"] += 1
            else:
                counts["neutral"] += 1

    batters = (
        db.query(_Player)
          .filter(_Player.mlb_last_season.is_(None))
          .filter(_Player.bdl_id.isnot(None))
          .all()
    )
    for row in batters:
        _apply(row, is_pitcher=False)

    pitchers = (
        db.query(_Pitcher)
          .filter(_Pitcher.mlb_last_season.is_(None))
          .filter(_Pitcher.bdl_id.isnot(None))
          .all()
    )
    for row in pitchers:
        _apply(row, is_pitcher=True)

    db.commit()
    return counts


# Only surface ratings stamped within this many days, so a stale rating
# (player went cold/quiet, nightly stopped running) doesn't linger.
_HEAT_FRESHNESS_DAYS = 2


def _heat_entry(db, row, is_pitcher: bool) -> dict:
    """Search-card-shaped block for one heat-list player."""
    team_display, team_code, _latest_yr = _latest_team_info(db, row.player_id, pitcher=is_pitcher)
    return {
        "player_id":    row.player_id,
        "name":         row.name,
        "team":         team_display,
        "team_code":    team_code,
        "position":     _shown_position(row),
        "is_pitcher":   is_pitcher,
        "heat_score":   row.heat_score,
        "heat_tier":    row.heat_tier,
        # Batter rows (Player model) don't map heat_role — getattr keeps the
        # serializer side-agnostic.
        "heat_role":    getattr(row, "heat_role", None),
        "heat_updated": row.heat_updated,
    }


def get_heat_leaders(tier: Optional[str] = None, limit: int = 10) -> dict:
    """Hottest / coldest qualified players league-wide, split six ways: hitters
    plus starters (heat_role="SP") and relievers (heat_role="RP") on each of
    the hot and cold sides. Keeps only ratings refreshed within
    `_HEAT_FRESHNESS_DAYS`; hot lists order by score desc, cold by score asc.
    Returns `hot_hitters` / `hot_starters` / `hot_relievers` and the cold trio,
    limited to the hot or cold half when `tier` is given. Pitchers whose
    heat_role hasn't been backfilled yet (null) appear in neither SP nor RP
    list until the next compute-heat run."""
    empty = {
        "hot_hitters": [], "cold_hitters": [],
        "hot_starters": [], "hot_relievers": [],
        "cold_starters": [], "cold_relievers": [],
    }
    if not connection.db_available():
        return empty

    from database.models import Pitcher as _Pitcher
    from database.models import Player as _Player

    cutoff = datetime.datetime.utcnow() - datetime.timedelta(days=_HEAT_FRESHNESS_DAYS)
    want_hot = tier in (None, "hot")
    want_cold = tier in (None, "cold")
    out: dict = dict(empty)

    with connection.get_session() as db:
        def _list(
            model, is_pitcher: bool, tiers: list[str], order_desc: bool,
            role: Optional[str] = None,
        ) -> list[dict]:
            order = model.heat_score.desc() if order_desc else model.heat_score.asc()
            q = (
                db.query(model)
                  .filter(model.heat_tier.in_(tiers))
                  .filter(model.heat_score.isnot(None))
                  .filter(model.heat_updated.isnot(None))
                  .filter(model.heat_updated >= cutoff)
            )
            if role is not None:
                q = q.filter(model.heat_role == role)
            rows = q.order_by(order).limit(limit).all()
            return [_heat_entry(db, r, is_pitcher) for r in rows]

        if want_hot:
            out["hot_hitters"]   = _list(_Player,  False, ["red_hot", "hot"], order_desc=True)
            out["hot_starters"]  = _list(_Pitcher, True,  ["red_hot", "hot"], order_desc=True, role="SP")
            out["hot_relievers"] = _list(_Pitcher, True,  ["red_hot", "hot"], order_desc=True, role="RP")
        if want_cold:
            out["cold_hitters"]   = _list(_Player,  False, ["ice_cold", "cold"], order_desc=False)
            out["cold_starters"]  = _list(_Pitcher, True,  ["ice_cold", "cold"], order_desc=False, role="SP")
            out["cold_relievers"] = _list(_Pitcher, True,  ["ice_cold", "cold"], order_desc=False, role="RP")
    return out


def init_db() -> dict:
    """Create database tables if they don't exist. Called once on startup.
    Returns connection.init_db()'s summary."""
    return connection.init_db() or {}


# ---------------------------------------------------------------------------
# Recent team form — the live game feed
# ---------------------------------------------------------------------------
#
# WHY THIS EXISTS. Three fields on the standings — the W-L record, the streak,
# and L10 — all come from BDL's `/standings`, which runs roughly 9.4 hours
# behind a game ending. The client papers over the record and the streak with a
# today-adjustment, but that adjustment decides "has the base already absorbed
# this game?" by comparing the game's start time against when we last fetched.
# That is a clock standing in for a count, and it is wrong in both directions:
# it drops games the base does not contain, and before it was fixed it added
# games the base already had.
#
# `/games` answers the same question by counting. A team's regular-season
# finals in the feed IS its games played; the standings row's `games_played` is
# what the base reflects; the difference is exactly how many games the base is
# missing. No timestamps involved. Measured 2026-09-03 against all 30 teams:
# 24 teams differed by 0 and 6 by 1, which is the one-game lag and nothing else.
#
# It also yields L10 for free, from the tail of the same sequence — validated
# 30/30 against BDL's own published `last_ten_games`, where 20 teams matched
# exactly and the other 10 matched one game back, i.e. the same absorption lag.

# The rolling window for L10. 20 days rather than the 14 that merely fits:
# pagination is per 100 games, so 16, 18 and 20 days all cost the same three
# requests, and 20 buys a margin of six games over the ten needed where 14 buys
# zero. A single rained-out week breaks a 14-day window; it does not break this.
_FORM_WINDOW_DAYS = 20

# The L10 denominator. Fewer than this many games is reported as the partial
# record over the games actually played — never padded out to ten, which would
# be a fabricated result and would be wrong for every team at once in the first
# fortnight of a season.
_LAST_N = 10


def _bdl_games_page_all(params: dict, *, cap: int = 60) -> list[dict]:
    """Every page of `/games` for `params`. `cap` bounds the walk so a cursor
    that never terminates cannot spin forever."""
    out: list[dict] = []
    cursor = None
    for i in range(cap):
        page = dict(params)
        page["per_page"] = 100          # /games rejects anything larger
        if cursor is not None:
            page["cursor"] = cursor
        # ⚠️ PACED, LIKE EVERY OTHER BATCH FETCH HERE. A whole season is 30
        # sequential pages; unpaced, that is 30 calls as fast as the network
        # allows, and this was the only multi-page walk in the file without
        # the sleep `_bdl_batch_season_stats` already uses between chunks. The
        # asymmetry is the bug — one 429 mid-walk truncates the baseline
        # silently, and a short baseline reads as "these teams have played
        # fewer games", which is exactly the absorption count this feeds.
        if i:
            time.sleep(_BDL_RATE_LIMIT_SLEEP)
        data = _bdl_get_json("games", page)
        out.extend(data.get("data") or [])
        cursor = (data.get("meta") or {}).get("next_cursor")
        if not cursor:
            break
    return out


def _decided_regular_finals(games: list[dict]) -> list[dict]:
    """Finished, decided, regular-season games, normalized and keyed by BDL
    TEAM ID.

    ⚠️ BDL TEAM ID, NOT ABBREVIATION, AND THAT IS THE WHOLE POINT. This app
    already carries four team maps for four different reasons (see
    `BDLRetroMatch.retroToBDL` on the client for why they cannot be merged),
    and every consumer of this data already holds a BDL id: the today-
    adjustment keys by it throughout, and the Standings tab has
    `lahmanToBDLTeamId` to reach it. Emitting abbreviations would have meant a
    fifth map, written here, to translate back to what callers already had.

    ⚠️ `season_type` MUST BE FILTERED. A season fetch returns spring training
    too — 451 of 2,909 games for 2026 — which inflates every team's game count
    by about thirty. Counting those against the standings' `games_played`
    produced differences of 27-33 games; filtering to `regular` collapsed them
    to 0 or 1.

    ⚠️ AND THE ALL-STAR GAME IS FILED AS `regular` WITH NO TEAMS. BDL ships
    2026-07-15 as "Unknown @ Unknown", STATUS_FINAL, 4-0, with team **id -1** on
    both sides. The id is the robust signal — a name check would depend on the
    string "UNK" — so any non-positive id is dropped.
    """
    out = []
    for g in games:
        if g.get("status") != "STATUS_FINAL":
            continue
        if g.get("season_type") != "regular":
            continue
        home_id = (g.get("home_team") or {}).get("id")
        away_id = (g.get("away_team") or {}).get("id")
        hr = (g.get("home_team_data") or {}).get("runs")
        ar = (g.get("away_team_data") or {}).get("runs")
        if not isinstance(home_id, int) or not isinstance(away_id, int):
            continue
        if home_id <= 0 or away_id <= 0 or home_id == away_id:
            continue
        if hr is None or ar is None or hr == ar:
            continue
        out.append({
            # Full timestamp, not a date: it is what orders a doubleheader's
            # two games correctly, and the tail of that order is L10.
            "date": g.get("date"),
            "home_id": home_id, "away_id": away_id,
            "home_runs": int(hr), "away_runs": int(ar),
        })
    out.sort(key=lambda r: r["date"] or "")
    return out


def _form_window_dates(today: datetime.date) -> list[str]:
    return [(today - datetime.timedelta(days=i)).isoformat()
            for i in range(_FORM_WINDOW_DAYS)]


def recent_team_form(season: int, today: Optional[datetime.date] = None) -> dict:
    """Per-team games played and last-ten record, counted from `/games`.

    Returns `{"as_of", "window", "teams": {ABBR: {...}}, "requests"}`.

    THE FETCH IS SPLIT, AND THAT IS A COST DECISION. `games_played` needs the
    whole season (30 requests, ~9s at 100 games a page — /games rejects a larger
    per_page). L10 needs only the recent window (3 requests). Fetching the
    season on every cache miss would cost thousands of BDL requests a day for a
    number that changes only when a game ends.

    So the season is split at the window boundary: everything BEFORE the window
    is a baseline that cannot change once the boundary has passed it, cached for
    a day and keyed on the boundary date; everything INSIDE the window is
    re-fetched live. `games_played` is the sum, so it stays exact while the
    per-request cost is three calls rather than thirty.

    ⚠️ L10 IS THE LAST TEN GAMES, NOT THE LAST TEN IN THE WINDOW. The baseline
    also keeps each team's last ten results before the boundary, and L10 is the
    tail of baseline-then-window. Once the regular season ends the window
    empties out game by game: on 2026-10-15 it held one to three games per team,
    so the Dodgers read 3-0 and the Rockies 1-1 where the truth was 8-2 and 2-8,
    and the app shows this L10 in place of the standings table's own whenever
    it counted any games.
    The postseason is not counted (`_decided_regular_finals`), so through
    October L10 stays the regular season's last ten.
    """
    today = today or datetime.datetime.utcnow().date()
    window = _form_window_dates(today)
    boundary = window[-1]                       # oldest date in the window

    # --- baseline: decided regular finals strictly before the window ---
    # Games played per team, and each team's last ten results (oldest first),
    # both counted before the boundary and so fixed once it has passed.
    def _build_baseline() -> dict:
        season_games = _bdl_games_page_all({"seasons[]": season})
        played: dict[int, int] = {}
        tail: dict[int, list[bool]] = {}
        for r in _decided_regular_finals(season_games):
            if (r["date"] or "")[:10] >= boundary:
                continue
            for team_id, won in ((r["home_id"], r["home_runs"] > r["away_runs"]),
                                 (r["away_id"], r["away_runs"] > r["home_runs"])):
                played[team_id] = played.get(team_id, 0) + 1
                tail[team_id] = (tail.get(team_id, []) + [won])[-_LAST_N:]
        return {"played": played, "tail": tail}

    # Keyed on the boundary date, so the day's roll invalidates it naturally
    # rather than on a timer that could straddle two boundaries.
    baseline = _cached(f"form_baseline:{season}:{boundary}",
                       _build_baseline, ttl=_TTL_HISTORICAL)
    played, tail = baseline["played"], baseline["tail"]

    # --- the live window ---
    window_games = _bdl_games_page_all({"dates[]": window})

    # ⚠️ ASSERT ON THE RANGE THAT CAME BACK, NOT THE ONE WE ASKED FOR. /games
    # accepts `team_ids[]`, `start_date` and `end_date`, returns 200, and
    # ignores them — a filter to three teams yields all thirty, and an August
    # range yields games from 2002. `dates[]` is the parameter it honours, and
    # this check is what would catch it silently ceasing to.
    returned = {(g.get("date") or "")[:10] for g in window_games if g.get("date")}
    unexpected = returned - set(window)
    if unexpected:
        raise ValueError(
            "BDL /games ignored dates[]: asked for "
            f"{window[-1]}..{window[0]} and got {len(unexpected)} other date(s), "
            f"e.g. {sorted(unexpected)[:3]}")

    results = _decided_regular_finals(window_games)
    per: dict[int, list[bool]] = {}
    for r in results:
        per.setdefault(r["home_id"], []).append(r["home_runs"] > r["away_runs"])
        per.setdefault(r["away_id"], []).append(r["away_runs"] > r["home_runs"])

    teams: dict[str, dict] = {}
    for team_id in set(per) | set(played):
        seq = per.get(team_id, [])
        last = (tail.get(team_id, []) + seq)[-_LAST_N:]
        wins = sum(1 for w in last if w)
        # JSON object keys are strings; the value is a BDL team id and every
        # consumer already holds one, so `int(key)` is the round trip.
        teams[str(team_id)] = {
            # The count the absorption compares against the standings row's
            # `games_played`. Their difference is how many games the base is
            # missing — a count, not an inference from a clock.
            "games_played":   played.get(team_id, 0) + len(seq),
            "last_ten_w":     wins,
            "last_ten_l":     len(last) - wins,
            # ⚠️ THE DENOMINATOR, because it is not always ten. Early in a
            # season a team has played fewer, and the honest answer is the
            # partial record over the games it actually played. A consumer that
            # renders "6-3" without noticing this reads as though a game is
            # missing; one that pads to ten invents a result.
            "last_ten_games": len(last),
            "window_games":   len(seq),
        }

    return {
        "as_of":   datetime.datetime.utcnow().isoformat() + "Z",
        "window":  {"from": window[-1], "to": window[0], "days": _FORM_WINDOW_DAYS},
        "teams":   teams,
        "window_requests": max(1, (len(window_games) + 99) // 100),
    }
