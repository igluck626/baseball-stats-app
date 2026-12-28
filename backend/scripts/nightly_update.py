"""Nightly update — the phase-FUNCTION LIBRARY that refreshes current-season stats.

This module is NOT an entry point and has no orchestrator. It holds the individual
phase functions (_update_batters, _update_pitchers, _update_standings,
_update_gamelogs, _update_stints, the _build_current_* entry builders, and
run_catchup_update); the ORCHESTRATION — the ordered phase list, the gamelog dedup
that must precede every gamelog reader, and the game-unit-leaderboard rebuild — lives
in `_run_nightly_update()` in `api/main.py`, which the Railway cron drives via
`run_nightly.py` -> `POST /admin/nightly-update`. `bulk_load.py` and main.py's
bulk-rebuild path also import these functions.

⚠️ Do NOT re-add a `main()` / CLI orchestrator here. A second copy of the phase list
is exactly the drift that once made this file and the endpoint diverge (the endpoint
had gamelog dedup + the game-unit leaderboard that this file's old `main()` lacked,
and this file had the team-stints phase the endpoint was missing). Add or reorder
phases in ONE place: `_run_nightly_update` in `api/main.py`.

The per-phase notes below document what each FUNCTION does.

Phase 1 (batters): per-player BallDontLie season_stats for standard counting
+ rate stats, upserted into the current-year row in player_seasons.

Phase 2 (pitchers): per-player BallDontLie season_stats for standard counting
+ rate stats (plus FIP and K/9 from BDL), upserted into the current-year row
in pitcher_seasons.

Neither phase writes WAR or the WAR-derived columns: those are stored values,
kept as they are and never refreshed (no Baseball-Reference fetch).

Phase 3 (standings): fetches the MLB Stats API standings endpoint and upserts the
current-season row in team_seasons for each team.

Phase 4 (game logs): for every active roster player (mlb_last_season =
current year), pulls per-game stats from the MLB Stats API and upserts
into batting_gamelogs / pitching_gamelogs. Idempotent — yesterday's games
are the only new rows; older games are upserted as no-ops.

Required env vars (set on the `nightly-update-cron` Railway service in
addition to the `baseball-stats-app` API service):
  • DATABASE_URL — same Postgres the API writes to
  • BDL_KEY      — BallDontLie GOAT-tier API key. Phase 1 and Phase 2
                   loop over every player at the BDL 5 req/sec ceiling,
                   so a missing key fails fast at the first call rather
                   than burning through a 22k-row walk on MLB-Stats-API
                   fallbacks.

Seasonal workflow
-----------------
BDL is the source of truth for the in-flight current season.
After each season ends (typically late October), the Lahman archive is
re-released with the just-completed year. Re-running lahman_load.py
permanently overwrites the current-season standings rows with
canonical Lahman numbers; the cutoff in lahman_load.py is "current year"
so the rollover is automatic on the next run after Lahman publishes.
"""

import datetime
import gc
import logging
import os
import sys

# ---------------------------------------------------------------------------
# Path setup
# ---------------------------------------------------------------------------
_SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
_BACKEND_DIR = os.path.dirname(_SCRIPTS_DIR)
sys.path.insert(0, os.path.join(_BACKEND_DIR, "api"))
sys.path.insert(0, _BACKEND_DIR)

from sqlalchemy import func as _sql_func              # noqa: E402

import data_service                                   # noqa: E402
import team_crosswalk                                 # noqa: E402
from database import connection, crud                 # noqa: E402
from database.models import (                          # noqa: E402
    BattingGameLog,
    Pitcher  as _Pitcher,
    PitcherSeason,
    Player   as _Player,
    PlayerSeason,
    TeamSeason,
)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s  %(levelname)-8s  %(message)s",
    datefmt="%H:%M:%S",
)
log = logging.getLogger(__name__)


# ---------------------------------------------------------------------------
# Batting (PlayerSeason)
# ---------------------------------------------------------------------------

def _safe_tb(br) -> int | None:
    """TB = H + 2·doubles + 3·triples + 4·HR. Returns None when H is
    missing on the bref row (and so the formula isn't computable).
    Treats null component fields as 0 so a single null 3B doesn't blow
    away the whole row's TB."""
    h = data_service._safe(br["H"]) if "H" in br.index else None
    if h is None:
        return None
    dbl = data_service._safe(br["2B"]) or 0 if "2B" in br.index else 0
    trp = data_service._safe(br["3B"]) or 0 if "3B" in br.index else 0
    hr  = data_service._safe(br["HR"]) or 0 if "HR" in br.index else 0
    return int(h + dbl + 2 * trp + 3 * hr)



def _build_current_batter_entry(
    player_id: int,
    bdl_id: int | None,
    current_year: int,
    bdl_stats: dict | None = None,
    mlb_debut: int | None = None,
) -> dict | None:
    """Build a player_seasons row for the current year. Caller is
    expected to pre-fetch BDL stats in bulk (`_fetch_bdl_batch_stats`)
    and pass the parsed dict in via `bdl_stats`. When the caller
    didn't pre-fetch (single-player paths, ad-hoc /admin calls) the
    function falls back to a per-player fetch — BDL when the row
    has a `bdl_id`, MLB Stats API otherwise.

    Returns None when no source has any data for the player this
    season (off-roster minor leaguer, retired, etc.). `mlb_debut`
    gates the unmapped-row warning — pre-2002 debuts predate BDL's
    coverage window and will never have a bdl_id, so logging them
    every nightly is pure noise. Modern (>=2002) debuts get the
    warning because they SHOULD be mapped.

    Never WAR or the WAR-derived columns, and no team / league: the upsert
    is column-additive, so the stored values stay as they are."""

    # Caller is expected to pre-fetch in a batch and pass it
    # through. If bdl_stats is None and the row has no bdl_id at
    # all, we skip — there's no MLB-Stats-API fallback anymore.
    # Player keeps their last known DB values until they get
    # mapped via `/admin/build-bdl-player-mapping`.
    if bdl_stats is None and bdl_id is None:
        # Suppress the warning for pre-2002 debuts — those rows
        # predate BDL's data coverage and will never get a bdl_id,
        # so the warning was flooding the nightly log with
        # thousands of useless lines. Modern players still log
        # so a real mapping gap stays visible.
        if mlb_debut is not None and mlb_debut >= 2002:
            log.warning(
                f"  skipping batter {player_id} — no bdl_id mapped, stats not updated"
            )
        return None

    if bdl_stats is None:
        return None

    entry: dict = {"year": current_year, "source": "bdl"}   # a new row is labelled, never NULL

    if bdl_stats:
        # Standard counting + rate stats from BDL (or MLB Stats API
        # fallback). Iterate so None values don't clobber stored
        # values. PA / CS / IBB / HBP / SF / SH / GIDP
        # are absent from BDL — they'll remain whatever the previous
        # nightly wrote, or NULL on a fresh row.
        for key in ("G", "AB", "R", "H", "doubles", "triples", "HR",
                    "RBI", "BB", "SO", "SB", "TB",
                    "BA", "OBP", "SLG", "OPS",
                    # MLB-Stats-API-only keys (fallback path) — BDL
                    # doesn't ship these, so they only land when
                    # the helper that fetched is the MLB API one.
                    "PA", "CS", "IBB", "HBP", "SF", "SH", "GIDP"):
            value = bdl_stats.get(key)
            if value is not None:
                entry[key] = value

    # balldontlie also sends an empty line for a man who hasn't played this year. Saved, it became a
    # season row: Drew Anderson (last played 2006) read as a 2026 player, and the row came back every
    # night. No games and nothing counted: nothing to write.
    if not any(v for k, v in entry.items() if k not in ("year", "source")):
        return None

    return entry


_BATCH_SIZE = 100


def _apply_season_pa(db, player_id: int, year: int, entry: dict) -> None:
    """Populate `entry["PA"]` for a batter's current-season row.

    BDL's `season_stats` doesn't carry plate appearances, so we sum
    per-game PA from this player's `batting_gamelogs` for `year` (the
    gamelog parser now stores BDL's `plate_appearances`). If no
    game-log PA is available yet (cold start, or the day's gamelogs
    haven't been ingested), we fall back to deriving PA from the
    season counting components (AB + BB + HBP + SF). Leaves `entry`
    untouched when neither source yields a positive total.

    ⚠️ Activity rule: if any game where he batted (AB or BB above 0) has an
    unknown PA, his season PA is unknown — None, never the short sum. Phase
    4b applies the same rule; this keeps the two in step if 4b fails."""
    unknown = db.query(BattingGameLog.player_id).filter(
        BattingGameLog.player_id == player_id,
        BattingGameLog.season == year,
        BattingGameLog.PA.is_(None),
        (_sql_func.coalesce(BattingGameLog.AB, 0) > 0) | (_sql_func.coalesce(BattingGameLog.BB, 0) > 0),
    ).first()
    if unknown is not None:
        entry["PA"] = None
        return
    pa_total = db.query(_sql_func.sum(BattingGameLog.PA)).filter(
        BattingGameLog.player_id == player_id,
        BattingGameLog.season == year,
        BattingGameLog.PA.isnot(None),
    ).scalar() or 0

    # Fallback: calculate from components if PA not stored.
    if pa_total == 0:
        pa_total = (entry.get("AB") or 0) + (entry.get("BB") or 0) + \
                   (entry.get("HBP") or 0) + (entry.get("SF") or 0)

    if pa_total:
        entry["PA"] = pa_total


def _update_batters(current_year: int) -> tuple[int, int, list[int]]:
    """Phase 1: walk every batter and refresh their current-season
    row. BDL is the per-player stats source (rate-limited to ≈4.5
    req/sec). Rookie discovery happens later in Phase 5 (active-roster walk)
    — without bref's batting page scrape there's no equivalent
    pre-loop discovery here. Phase 5's coverage is strictly better
    for active players anyway."""
    # Pre-flight the BDL key so we fail fast if the cron service
    # is missing it, before iterating thousands of players and
    # silently falling back to MLB Stats API on every one of them.
    data_service._get_bdl_key()

    # Pre-load the bdl_id + mlb_debut maps in one query so the
    # per-player loop doesn't issue a SELECT for each row.
    # `mlb_debut` is needed to gate the unmapped-row warning —
    # pre-2002 debuts predate BDL coverage and skip silently.
    with connection.get_session() as db:
        player_ids = crud.get_all_player_ids(db)
        bio_rows = (
            db.query(_Player.player_id, _Player.bdl_id, _Player.mlb_debut)
              .filter(_Player.player_id.in_(player_ids))
              .all()
        )
        bdl_id_map: dict[int, int | None]    = {r.player_id: r.bdl_id    for r in bio_rows}
        bdl_id_map = data_service._without_shared_bdl_ids(
            bdl_id_map, data_service._shared_bdl_ids(db), "batters")
        debut_map:  dict[int, int | None]    = {r.player_id: r.mlb_debut for r in bio_rows}
    with connection.get_session() as db:
        last_year_lines = data_service._carried_over_batting(db, current_year)
    bdl_mapped = sum(1 for v in bdl_id_map.values() if v is not None)
    log.info(
        f"{len(player_ids)} batters in database "
        f"({bdl_mapped} BDL-mapped; batch size: {_BATCH_SIZE})"
    )

    # Single bulk fetch of every BDL-mapped batter's season stats —
    # collapses what used to be ~2,200 individual HTTP calls (each
    # gated by a 0.22s sleep, hence the prior 89-minute runtime)
    # into ~44 batched calls of 50 player_ids each. Unmapped rows
    # still fall through to their per-player MLB Stats API fetch
    # inside the build helper.
    log.info("Pre-fetching BDL batter stats in batches...")
    bdl_ids_to_fetch = sorted({v for v in bdl_id_map.values() if v is not None})
    raw_batch = data_service._fetch_bdl_batch_stats(bdl_ids_to_fetch, current_year)
    bdl_stats_by_bdl_id: dict[int, dict] = {
        bdl_id: data_service._parse_bdl_batter_row(row)
        for bdl_id, row in raw_batch.items()
    }
    log.info(
        f"  BDL batter batch returned stats for {len(bdl_stats_by_bdl_id)}/"
        f"{len(bdl_ids_to_fetch)} mapped players"
    )

    updated = 0
    skipped = 0
    failed: list[int] = []

    # Batch-process: build entries for 100 players, flush them all in
    # one DB session, then drop intermediates and gc.collect before the
    # next batch. Caps peak working-set size regardless of input length.
    for start in range(0, len(player_ids), _BATCH_SIZE):
        batch_ids = player_ids[start:start + _BATCH_SIZE]
        batch_entries: list[tuple[int, dict]] = []

        for player_id in batch_ids:
            try:
                bdl_id = bdl_id_map.get(player_id)
                bdl_stats = bdl_stats_by_bdl_id.get(bdl_id) if bdl_id else None
                entry = _build_current_batter_entry(
                    player_id,
                    bdl_id,
                    current_year,
                    bdl_stats=bdl_stats,
                    mlb_debut=debut_map.get(player_id),
                )
                # Last year's line again, for a man who hasn't batted this year.
                if entry is None or data_service._is_carried_over_batting(entry, last_year_lines.get(player_id)):
                    skipped += 1
                    continue
                batch_entries.append((player_id, entry))
            except Exception as exc:
                log.error(f"batter {player_id} FAILED: {exc}")
                failed.append(player_id)
            # No per-player BDL sleep — the batch pre-fetch already
            # paced the HTTP calls. MLB Stats API fallback (only for
            # unmapped rows) doesn't have a documented rate limit;
            # the small unmapped set won't burst hard enough to
            # warrant throttling.

        if batch_entries:
            with connection.get_session() as db:
                for pid, entry in batch_entries:
                    _apply_season_pa(db, pid, current_year, entry)
                    crud.save_player_seasons(db, pid, [entry])
            updated += len(batch_entries)

        # Free intermediate state before the next batch.
        del batch_entries
        del batch_ids
        gc.collect()

        # Progress logging every 10 batches (~1k players).
        batch_num = start // _BATCH_SIZE + 1
        if batch_num % 10 == 0 or start + _BATCH_SIZE >= len(player_ids):
            log.info(
                f"  batters batch {batch_num}: "
                f"processed={min(start + _BATCH_SIZE, len(player_ids))}/{len(player_ids)}, "
                f"updated={updated}, skipped={skipped}, failed={len(failed)}"
            )

    return updated, skipped, failed


# ---------------------------------------------------------------------------
# Pitching (PitcherSeason)
# ---------------------------------------------------------------------------

def _build_current_pitcher_entry(
    player_id: int,
    bdl_id: int | None,
    current_year: int,
    bdl_stats: dict | None = None,
    mlb_debut: int | None = None,
) -> dict | None:
    """Build a pitcher_seasons row for the current year. Same shape
    as the batter builder — caller passes pre-fetched BDL stats
    in via `bdl_stats`. `mlb_debut` gates the unmapped-row warning
    so pre-2002 debuts (outside BDL coverage) skip silently. Never WAR
    or the WAR-derived columns (see `_build_pitcher_season_entry`)."""

    override = bdl_stats
    if override is None and bdl_id is None:
        if mlb_debut is not None and mlb_debut >= 2002:
            log.warning(
                f"  skipping pitcher {player_id} — no bdl_id mapped, stats not updated"
            )
        return None

    if override is None:
        return None

    # `_build_pitcher_season_entry` recognizes FIP / K_per9 keys in
    # the override dict — they flow through cleanly from BDL.
    return data_service._build_pitcher_season_entry(
        player_id,
        current_year,
        mlb_api_stats=override,
    )


def _update_pitchers(current_year: int) -> tuple[int, int, list[int]]:
    """Phase 2: pitcher counterpart to `_update_batters`. BDL is the
    per-pitcher stats source (including FIP and K/9). Discovery
    deferred to Phase 5."""
    # Pre-flight the BDL key — same fail-fast pattern as Phase 1.
    data_service._get_bdl_key()

    with connection.get_session() as db:
        pitcher_ids = data_service.pitcher_ids_to_refresh(db, current_year)
        bio_rows = (
            db.query(_Pitcher.player_id, _Pitcher.bdl_id, _Pitcher.mlb_debut)
              .filter(_Pitcher.player_id.in_(pitcher_ids))
              .all()
        )
        bdl_id_map: dict[int, int | None] = {r.player_id: r.bdl_id    for r in bio_rows}
        bdl_id_map = data_service._without_shared_bdl_ids(
            bdl_id_map, data_service._shared_bdl_ids(db), "pitchers")
        debut_map:  dict[int, int | None] = {r.player_id: r.mlb_debut for r in bio_rows}
        last_year_lines = data_service._carried_over_pitching(db, current_year)
    bdl_mapped = sum(1 for v in bdl_id_map.values() if v is not None)
    log.info(
        f"{len(pitcher_ids)} pitchers in database "
        f"({bdl_mapped} BDL-mapped; batch size: {_BATCH_SIZE})"
    )

    # Single bulk fetch of every BDL-mapped pitcher — same pattern
    # as the batter phase. ~1,500 pitchers in 50-id chunks = ~30
    # batched calls, ~7 seconds of inter-batch sleep total.
    log.info("Pre-fetching BDL pitcher stats in batches...")
    bdl_ids_to_fetch = sorted({v for v in bdl_id_map.values() if v is not None})
    raw_batch = data_service._fetch_bdl_batch_stats(bdl_ids_to_fetch, current_year)
    bdl_stats_by_bdl_id: dict[int, dict] = {
        bdl_id: data_service._parse_bdl_pitcher_row(row)
        for bdl_id, row in raw_batch.items()
    }
    log.info(
        f"  BDL pitcher batch returned stats for {len(bdl_stats_by_bdl_id)}/"
        f"{len(bdl_ids_to_fetch)} mapped players"
    )

    updated = 0
    skipped = 0
    failed: list[int] = []

    for start in range(0, len(pitcher_ids), _BATCH_SIZE):
        batch_ids = pitcher_ids[start:start + _BATCH_SIZE]
        batch_entries: list[tuple[int, dict]] = []

        for player_id in batch_ids:
            try:
                bdl_id = bdl_id_map.get(player_id)
                bdl_stats = bdl_stats_by_bdl_id.get(bdl_id) if bdl_id else None
                entry = _build_current_pitcher_entry(
                    player_id,
                    bdl_id,
                    current_year,
                    bdl_stats=bdl_stats,
                    mlb_debut=debut_map.get(player_id),
                )
                # Last year's line again, for a man who hasn't pitched this year.
                if entry is None or data_service._is_carried_over(entry, last_year_lines.get(player_id)):
                    skipped += 1
                    continue
                batch_entries.append((player_id, entry))
            except Exception as exc:
                log.error(f"pitcher {player_id} FAILED: {exc}")
                failed.append(player_id)
            # No per-player BDL sleep — batch already paced it.

        if batch_entries:
            with connection.get_session() as db:
                for pid, entry in batch_entries:
                    crud.save_pitcher_seasons(db, pid, [entry])
            updated += len(batch_entries)

        del batch_entries
        del batch_ids
        gc.collect()

        batch_num = start // _BATCH_SIZE + 1
        if batch_num % 10 == 0 or start + _BATCH_SIZE >= len(pitcher_ids):
            log.info(
                f"  pitchers batch {batch_num}: "
                f"processed={min(start + _BATCH_SIZE, len(pitcher_ids))}/{len(pitcher_ids)}, "
                f"updated={updated}, skipped={skipped}, failed={len(failed)}"
            )

    return updated, skipped, failed


# ---------------------------------------------------------------------------
# Standings (TeamSeason)
# ---------------------------------------------------------------------------
# Sourced from the MLB Stats API standings endpoint — see
# `_update_standings` below for the full payload and field map. The
# previous scrape path is gone; it only ever produced
# W/L/win_pct/rank, and the new path covers those plus streak / L10 /
# home / away / run differential / clinch indicators / magic /
# elimination numbers.


def _build_team_meta_by_id() -> dict[str, tuple[str, str]]:
    """{team_id → (franch_id, team_name)} from team_seasons. Most-recent
    year wins so we always pick up the current Lahman code + display
    name (e.g. the Angels' team_id flipped ANA→LAA at some point —
    sorting by year desc surfaces the latest in-use shape).

    Used by the standings refresh to look up franch_id + display name
    from a Lahman team_id. The MLB-numeric-id → Lahman map below is
    the entry point; this provides the rest of the row metadata."""
    mapping: dict[str, tuple[str, str]] = {}
    with connection.get_session() as db:
        rows = (
            db.query(TeamSeason.team_id, TeamSeason.franch_id, TeamSeason.team_name, TeamSeason.year)
              .order_by(TeamSeason.year.desc())
              .all()
        )
        for r in rows:
            if r.team_id and r.team_id not in mapping:
                mapping[r.team_id] = (r.franch_id, r.team_name)
    return mapping


# BDL league/division string → our (league code, division letter)
# tuple. BDL ships "American"/"National" and "East"/"Central"/"West"
# on the standings payload; map to our 2-letter / 1-letter codes
# stored on team_seasons.
_BDL_LEAGUE_TO_CODE: dict[str, str] = {
    "American": "AL", "National": "NL",
    "AL": "AL", "NL": "NL",  # tolerate either spelling
}
_BDL_DIVISION_TO_CODE: dict[str, str] = {
    "East":    "E", "Central": "C", "West":    "W",
}


def _streak_code_from_int(streak: object) -> str | None:
    """BDL ships `streak` as a signed integer (+5 = W5, -3 = L3).
    Our `streak_code` column wants the legacy string form."""
    if streak is None or streak == 0:
        return None
    try:
        n = int(streak)
    except (TypeError, ValueError):
        return None
    if n == 0:
        return None
    return f"W{n}" if n > 0 else f"L{-n}"


def _parse_last_ten(s: object) -> tuple[int | None, int | None]:
    """\"8-2\" → (8, 2). (None, None) on missing / malformed input."""
    if not s or not isinstance(s, str) or "-" not in s:
        return None, None
    parts = s.split("-", 1)
    try:
        return int(parts[0]), int(parts[1])
    except (TypeError, ValueError):
        return None, None


def _update_standings(current_year: int) -> tuple[int, int]:
    """Refresh current-season standings via BDL `/standings?season=N`
    and upsert into team_seasons. Returns (teams_updated,
    lookup_failures). All MLB Stats API calls removed for App
    Store compliance.

    BDL ships everything we need: W/L, win_pct, streak (signed int),
    last_ten_games ("8-2"), home/road wins+losses, points_for/against
    (runs), games_behind, magic_number_division, clincher. The rank
    within a division is derived locally from `division_games_behind`
    since BDL doesn't ship a per-division rank field directly."""
    team_meta = _build_team_meta_by_id()
    if not team_meta:
        log.warning("team_seasons is empty — cannot resolve franch_id / team_name; skipping standings refresh")
        return 0, 0

    try:
        payload = data_service._bdl_get_json(
            "standings", {"season": current_year},
        )
    except Exception as exc:
        log.error(f"standings fetch failed: {exc}", exc_info=True)
        # Raised, not (0, 0): that read as "nothing to update, nothing failed". The nightly
        # catches it as a problem and goes on with the game logs.
        raise

    rows_by_division: dict[tuple[str, str], list[dict]] = {}
    failed_lookups: list[str] = []

    for t in payload.get("data") or []:
        team_obj  = t.get("team") or {}
        bdl_team_id = team_obj.get("id")
        team_id = data_service._BDL_TO_LAHMAN_TEAM_MAP.get(bdl_team_id)
        if team_id is None:
            failed_lookups.append(team_obj.get("abbreviation") or str(bdl_team_id))
            continue
        meta = team_meta.get(team_id)
        if meta is None:
            failed_lookups.append(team_id)
            continue
        franch_id, full_team_name = meta

        league   = _BDL_LEAGUE_TO_CODE.get(team_obj.get("league") or "")
        division = _BDL_DIVISION_TO_CODE.get(team_obj.get("division") or "")
        if not league or not division:
            failed_lookups.append(team_id)
            continue

        wins   = int(t.get("wins") or 0)
        losses = int(t.get("losses") or 0)
        wp_raw = t.get("win_percent")
        try:
            win_pct = float(wp_raw) if wp_raw is not None else (
                round(wins / (wins + losses), 3) if (wins + losses) > 0 else None
            )
        except (TypeError, ValueError):
            win_pct = None

        last10_w, last10_l = _parse_last_ten(t.get("last_ten_games"))

        # `games_behind` from BDL is numeric (0 for division leader).
        # Our column stores a string ("-" / "2.5"). Re-shape so the
        # iOS standings card renders the same as the MLB-Stats-API era.
        gb_raw = t.get("games_behind")
        if gb_raw is None or gb_raw == 0:
            games_back_str = "-"
        else:
            try:
                gb_f = float(gb_raw)
                games_back_str = "-" if gb_f == 0 else f"{gb_f:g}"
            except (TypeError, ValueError):
                games_back_str = "-"

        row = {
            "year":      current_year,
            "team_id":   team_id,
            "franch_id": franch_id,
            "team_name": full_team_name or team_obj.get("display_name"),
            "league":    league,
            "division":  division,
            # Rank is filled in below once we have the full division.
            "rank":      None,
            "G":         int(t.get("games_played") or (wins + losses)),
            "W":         wins,
            "L":         losses,
            "win_pct":   win_pct,
            # BDL uses NBA-style points_for/against — those values
            # are runs scored / runs allowed for MLB.
            "runs_scored":  t.get("points_for"),
            "runs_allowed": t.get("points_against"),

            "streak_code":          _streak_code_from_int(t.get("streak")),
            "last_ten_w":           last10_w,
            "last_ten_l":           last10_l,
            "home_w":               t.get("home_wins"),
            "home_l":               t.get("home_losses"),
            "away_w":               t.get("road_wins"),
            "away_l":               t.get("road_losses"),
            "games_back":           games_back_str,
            "wild_card_games_back": None,  # BDL doesn't ship this directly
            "clinch_indicator":     t.get("clincher"),
            "division_leader":      (gb_raw == 0),
            "clinched":             bool(t.get("clincher")),
            "magic_number":         (str(t.get("magic_number_division"))
                                     if t.get("magic_number_division") is not None
                                     else None),
            "elimination_number":   None,
            "_division_gb": float(t.get("division_games_behind") or 0),
        }
        rows_by_division.setdefault((league, division), []).append(row)

    rows_to_save: list[dict] = []
    for _key, rows in rows_by_division.items():
        # Rank within division by `division_games_behind` asc.
        rows.sort(key=lambda r: r["_division_gb"])
        for idx, r in enumerate(rows, 1):
            r["rank"] = idx
            r.pop("_division_gb", None)
            rows_to_save.append(r)

    # Wild-card games back. BDL doesn't ship this so we derive it
    # locally. Per-league: division leaders (rank == 1) sit above the
    # WC race and get "-". Among the remaining teams, the one with the
    # highest win pct is the WC leader (gets "-"); every other non-DL
    # team's WCGB is the standard formula
    #     ((wc_W - team_W) + (team_L - wc_L)) / 2
    # so a team tied with the leader reads 0 ("-"), and the next slot
    # back reads 0.5, 1, 1.5, ... matching MLB's published WCGB column.
    rows_by_league: dict[str, list[dict]] = {}
    for r in rows_to_save:
        rows_by_league.setdefault(r["league"], []).append(r)
    for league_rows in rows_by_league.values():
        non_dl = [r for r in league_rows if r["rank"] != 1]
        if non_dl:
            non_dl.sort(key=lambda r: r["win_pct"] or 0.0, reverse=True)
            wc_leader = non_dl[0]
            wc_W = wc_leader["W"] or 0
            wc_L = wc_leader["L"] or 0
            wc_leader["wild_card_games_back"] = "-"
            for r in non_dl[1:]:
                gb_f = ((wc_W - (r["W"] or 0)) + ((r["L"] or 0) - wc_L)) / 2.0
                r["wild_card_games_back"] = "-" if gb_f == 0 else f"{gb_f:g}"
    for r in rows_to_save:
        if r["rank"] == 1:
            r["wild_card_games_back"] = "-"

    if rows_to_save:
        with connection.get_session() as db:
            crud.save_team_seasons(db, rows_to_save)

    log.info(f"standings: updated {len(rows_to_save)} teams, {len(failed_lookups)} unmatched")
    if failed_lookups:
        log.warning(f"unmatched standings entries: {failed_lookups}")

    return len(rows_to_save), len(failed_lookups)


# ---------------------------------------------------------------------------
# Game logs (batting + pitching)
# ---------------------------------------------------------------------------
# Per-call MLB Stats API fetch lands all of yesterday's games in the upsert,
# and is a no-op for already-stored older games (merge by composite PK).
# We pace the calls to avoid tripping rate limits.

_GAMELOG_SLEEP_SECONDS = 0.2
_GAMELOG_LOG_EVERY    = 50


def _ids_with_current_season(season_model, current_year: int) -> list[int]:
    """Distinct player_ids that have a row in the given seasons table for
    the current year. Reflects "actually played this season" (since the
    row was just written by phases 1/2), which is more precise than
    Player.mlb_last_season — the latter counts roster entries that may
    not have appeared in any games yet."""
    with connection.get_session() as db:
        rows = (
            db.query(season_model.player_id)
            .filter(season_model.year == current_year)
            .distinct()
            .all()
        )
    return [r.player_id for r in rows]


# ⚠️ Official scoring changes reach balldontlie days after a game (2026: a hit
# ruled an error, runs ruled unearned — Kyle Harrison 08-11, 8 ER -> 3), so the
# nightly re-reads the last 30 days of finals, not just last night. Every save
# goes through crud's keep-known rule: a correction (value -> value) lands, a
# line re-shipped without its detail never blanks a stored value. About one
# /stats call per game (~450 at the height of the season) against a 600-a-minute
# limit; nothing extra in the offseason.
_REREAD_DAYS = 30


def _update_gamelogs(current_year: int) -> dict:
    """Refresh per-game logs for the last 30 days of finals (see
    _REREAD_DAYS) via the BDL game-centric path. The window includes
    `today_utc` because BDL buckets games by UTC start time — a single MLB
    schedule night spans two UTC dates (ET evening games cross
    midnight UTC; PT evening games start fully into UTC tomorrow).
    Overlap is safe via the gamelog PK.

    Returns the counts the nightly status endpoint surfaces. Two
    fields kept for backward compatibility with old status shapes:
        batters_processed   — set to bat_rows so existing dashboards keep working
        pitchers_processed  — set to pit_rows likewise
        batter_games_saved  — total batting rows upserted
        pitcher_games_saved — total pitching rows upserted
        batters_failed      — dates whose fetch/save failed (also `dates_failed`, `failed_dates`)
        pitchers_failed     — same
    """
    # BDL indexes games by UTC start time, NOT by MLB's local-calendar
    # schedule day. A single MLB "Tuesday night" slate splits across two
    # UTC dates: ET-night games (~19:00 ET) cross midnight UTC, and PT-
    # night games (~19:00 PT) start fully into "UTC tomorrow". The
    # nightly cron runs at ~04:00 UTC, when those games have just
    # finished — so we query BOTH `yesterday_utc` AND `today_utc` to
    # capture the full local-night slate. Overlap is safe: the
    # (player_id, game_id) PK on the gamelog tables makes any duplicate
    # row a no-op upsert.
    today_utc     = datetime.date.today()
    target_dates  = [(today_utc - datetime.timedelta(days=n)).isoformat()
                     for n in range(_REREAD_DAYS, -1, -1)]     # the last 30 days + today
    log.info(f"  BDL gamelogs target dates: {target_dates}")

    bat_rows = 0
    pit_rows = 0
    games    = 0
    skipped  = 0
    per_date_results: list[dict] = []
    failed_dates: list[str] = []
    for date_str in target_dates:
        log.info(f"  BDL gamelogs: fetching for {date_str}")
        try:
            r = data_service.save_bdl_gamelogs_for_date(date_str)
        except Exception as exc:
            # Catch + log the stack so a transient BDL failure
            # doesn't crater the whole gamelog phase silently. The
            # other date still runs.
            log.exception(f"  BDL gamelogs phase FAILED for {date_str}: {exc}")
            r = {
                "status":   "error",
                "bat_rows": 0, "pit_rows": 0, "games": 0,
                "skipped_unmapped_players": 0,
            }
        per_date_results.append({"date": date_str, **r})
        if r.get("status") == "error":
            failed_dates.append(date_str)
        bat_rows += int(r.get("bat_rows") or 0)
        pit_rows += int(r.get("pit_rows") or 0)
        games    += int(r.get("games")    or 0)
        skipped  += int(r.get("skipped_unmapped_players") or 0)
        log.info(
            f"  BDL gamelogs {date_str}: "
            f"{int(r.get('games') or 0)} games, "
            f"{int(r.get('bat_rows') or 0)} batting rows, "
            f"{int(r.get('pit_rows') or 0)} pitching rows"
        )

    log.info(
        f"  BDL gamelogs TOTAL across {target_dates}: "
        f"{games} games, {bat_rows} batting rows, {pit_rows} pitching rows, "
        f"{skipped} games with no mapped players"
    )

    # `bat_ids`/`pit_ids` aren't iterated anymore — left here as
    # an informational count for the log line, matching the prior
    # phase header's "active batters / active pitchers" output.
    bat_ids = _ids_with_current_season(PlayerSeason,  current_year)
    pit_ids = _ids_with_current_season(PitcherSeason, current_year)
    log.info(
        f"  active batters in DB: {len(bat_ids)}, "
        f"active pitchers in DB: {len(pit_ids)} (informational)"
    )

    return {
        "batters_processed":   bat_rows,
        "pitchers_processed":  pit_rows,
        "batter_games_saved":  bat_rows,
        "pitcher_games_saved": pit_rows,
        # Dates whose fetch or save failed. These were hard-coded 0 — a night that lost every date
        # still reported no failures. The two per-side keys stay (older readers) and carry the
        # date count; `failed_dates` names them, newest last.
        "batters_failed":      len(failed_dates),
        "pitchers_failed":     0,
        "dates_failed":        len(failed_dates),
        "failed_dates":        failed_dates,
        "bdl_games_fetched":   games,
        "bdl_skipped_games":   skipped,
    }


# ---------------------------------------------------------------------------
# Catch-up update
# ---------------------------------------------------------------------------
#
# ⚠️ THE SCHEDULE BELOW IS WHAT WAS INTENDED, NOT WHAT RUNS. Measured by
# sampling `/teams/standings`' `last_updated` every 15 minutes for 24 hours
# (2026-09-02 to 09-03): there is exactly ONE refresh a day, landing between
# 14:42 and 15:12 UTC, and the two observed stamps were 23h57m apart. No run
# at 02:00 UTC and none at 21:00 UTC.
#
# That mattered: the earlier wording sent an investigation looking for an
# evening job that would have closed the today-adjustment's cutoff hours
# before it actually closes, and cost a round of work to disprove. The
# schedule lives in Railway's dashboard, outside this repo, so a comment here
# can only ever be a claim about it — treat `docs/standings-freshness.log`,
# which records observed refreshes, as the source of truth.
#
# WHAT WAS INTENDED: a second Railway cron job calling
# `POST /admin/catchup-update` daily at 21:00 UTC (≈2 PM PT) — after the
# morning and early-afternoon games have finished and BDL has had several
# hours to absorb their season totals, but before the evening slate
# first-pitches, since a single morning nightly misses late West Coast finals.
# The endpoint exists and works; only the cron is absent.

def run_catchup_update() -> dict:
    """Lightweight refresh: refetch BDL season stats for every
    bdl-mapped active player whose DB `G` is still behind BDL's
    `batting_gp` / `pitching_gp`.

    Operates on the full active roster rather than a date slice.
    The previous design pulled `seen_pids` from yesterday's BDL
    `/stats` payload, which silently dropped players whose game
    rows weren't returned (off-day for some teams, late-PT data
    lag, BDL bucketing quirks). The new design queries
    `players` / `pitchers` for `bdl_id IS NOT NULL AND
    mlb_last_season IS NULL`, batch-fetches `/season_stats` for
    every active bdl_id, and compares against the current
    `player_seasons` / `pitcher_seasons` G column. No game-row
    iteration; no dependence on which date BDL files a late game
    under.

    Same per-player decision the date-based path used: bump on
    `bdl_g > db_g`, otherwise mark `already_current`. Two-way
    players (Ohtani) are processed once per side and each side
    is independently advanced.

    Keeps the doubleheader catch-up phase. Never fetches or writes
    WAR (stored values, no Baseball-Reference fetch).

    Returns counts: `{active_batters_checked,
    active_pitchers_checked, updated, already_current, no_bdl_data,
    failed, doubleheader_dates_checked,
    doubleheader_dates_backfilled}`.
    """
    if not connection.db_available():
        return {"status": "no_db"}
    # Fail fast on missing BDL_KEY — same convention as the full
    # nightly so a misconfigured cron service doesn't burn through
    # mlb-stats-api fallbacks before anyone notices.
    data_service._get_bdl_key()

    current_year = data_service._current_year()

    counts = {
        "active_batters_checked":          0,
        "active_pitchers_checked":         0,
        "updated":                         0,
        "already_current":                 0,
        "no_bdl_data":                     0,
        "failed":                          0,
        "doubleheader_dates_checked":      0,
        "doubleheader_dates_backfilled":   0,
    }

    def _run_dh_catchup() -> None:
        """Scan this season's BDL `/games` for any matchup BDL ships
        twice on the same date (doubleheader), check which of those
        game ids are missing from `batting_gamelogs`, and re-ingest
        the affected dates. Restricted to past dates within the last
        14 days — older misses may no longer be retrievable, and
        today's still-live games are out of scope. Mutates `counts`
        in place; logs and swallows network/DB failures so the rest
        of the catch-up isn't disturbed."""
        log.info("[catchup] scanning for missing doubleheaders this season")
        try:
            dh = data_service.find_missing_doubleheaders(current_year)
        except Exception as exc:
            log.warning(f"[catchup] doubleheader scan failed: {exc}")
            return
        today_et = datetime.datetime.now(
            data_service._MLB_LOCAL_TZ,
        ).date()
        cutoff_et = today_et - datetime.timedelta(days=14)
        candidates: list[str] = []
        for d_str in (dh.get("missing_dates") or []):
            try:
                d = datetime.date.fromisoformat(d_str)
            except ValueError:
                continue
            if cutoff_et <= d < today_et:
                candidates.append(d_str)
        counts["doubleheader_dates_checked"] = len(candidates)
        for d_str in candidates:
            log.info(
                f"[catchup] backfilling missing doubleheader date {d_str}"
            )
            try:
                r = data_service.save_bdl_gamelogs_for_date(d_str)
                if r.get("status") == "ok" and (r.get("games") or 0) > 0:
                    counts["doubleheader_dates_backfilled"] += 1
            except Exception as exc:
                log.warning(
                    f"[catchup] doubleheader backfill {d_str} failed: {exc}"
                )

    # 1. Pull every bdl-mapped active player from the DB. Active =
    #    `mlb_last_season IS NULL` (same retired flag iOS reads).
    #    Mapped   = `bdl_id IS NOT NULL` so the batch fetch below
    #    actually has something to query against. Two-way players
    #    (Ohtani) carry the same bdl_id on both bio tables; the
    #    union de-dupes at fetch time.
    with connection.get_session() as db:
        data_service.pitcher_ids_to_refresh(db, current_year)   # a first-time position-player pitcher joins `pitchers`
        bat_bio = (
            db.query(_Player.player_id, _Player.bdl_id, _Player.mlb_debut)
              .filter(_Player.bdl_id.isnot(None))
              .filter(_Player.mlb_last_season.is_(None))
              .all()
        )
        pit_bio = (
            db.query(_Pitcher.player_id, _Pitcher.bdl_id, _Pitcher.mlb_debut)
              .filter(_Pitcher.bdl_id.isnot(None))
              .filter(_Pitcher.mlb_last_season.is_(None))
              .all()
        )
        bat_g_rows = (
            db.query(PlayerSeason.player_id, PlayerSeason.G)
              .filter(PlayerSeason.year == current_year)
              .all()
        )
        pit_g_rows = (
            db.query(PitcherSeason.player_id, PitcherSeason.G)
              .filter(PitcherSeason.year == current_year)
              .all()
        )
    bat_bdl_map: dict[int, int]          = {r.player_id: int(r.bdl_id) for r in bat_bio}
    bat_debut_map: dict[int, int | None] = {r.player_id: r.mlb_debut   for r in bat_bio}
    pit_bdl_map: dict[int, int]          = {r.player_id: int(r.bdl_id) for r in pit_bio}
    with connection.get_session() as db:
        _shared = data_service._shared_bdl_ids(db)
        last_year_lines = data_service._carried_over_pitching(db, current_year)
        last_year_bats = data_service._carried_over_batting(db, current_year)
    bat_bdl_map = data_service._without_shared_bdl_ids(bat_bdl_map, _shared, "catchup batters")
    pit_bdl_map = data_service._without_shared_bdl_ids(pit_bdl_map, _shared, "catchup pitchers")
    pit_debut_map: dict[int, int | None] = {r.player_id: r.mlb_debut   for r in pit_bio}
    bat_db_g: dict[int, int | None] = {r.player_id: r.G for r in bat_g_rows}
    pit_db_g: dict[int, int | None] = {r.player_id: r.G for r in pit_g_rows}

    counts["active_batters_checked"]  = len(bat_bdl_map)
    counts["active_pitchers_checked"] = len(pit_bdl_map)
    log.info(
        "[catchup] active mapped players: batters=%d pitchers=%d",
        len(bat_bdl_map), len(pit_bdl_map),
    )

    # 2. Batch-fetch BDL season stats for every active bdl_id.
    #    Union across sides so a two-way player's single profile
    #    powers both decisions. `_fetch_bdl_batch_stats` chunks
    #    in 50s and paginates each chunk; rate-limits between
    #    chunks via `_BDL_RATE_LIMIT_SLEEP`.
    bdl_ids_to_fetch: set[int] = set()
    bdl_ids_to_fetch.update(bat_bdl_map.values())
    bdl_ids_to_fetch.update(pit_bdl_map.values())
    if not bdl_ids_to_fetch:
        log.warning("[catchup] no active mapped players — nothing to check")
        _run_dh_catchup()
        return {"status": "ok", **counts}
    raw_batch = data_service._fetch_bdl_batch_stats(
        sorted(bdl_ids_to_fetch), current_year,
    )
    bat_parsed: dict[int, dict] = {
        bdl_id: data_service._parse_bdl_batter_row(row)
        for bdl_id, row in raw_batch.items()
    }
    pit_parsed: dict[int, dict] = {
        bdl_id: data_service._parse_bdl_pitcher_row(row)
        for bdl_id, row in raw_batch.items()
    }
    log.info(
        "[catchup] BDL returned rows for %d/%d active bdl_ids",
        len(raw_batch), len(bdl_ids_to_fetch),
    )

    # 3. Per-player compare-and-write. Decision logic mirrors the
    #    old date-based path: bdl_g > db_g → rebuild the season
    #    entry and save; otherwise the DB is at-or-ahead of BDL
    #    and we tick `already_current`. Two-way players hit both
    #    branches and each side is advanced independently. `no_bdl_data`
    #    catches the case where BDL has the bdl_id mapped but
    #    didn't ship a season_stats row this year (rookie call-up
    #    not yet stamped, IL stash with 0 GP, etc.).
    all_pids = sorted(set(bat_bdl_map.keys()) | set(pit_bdl_map.keys()))
    with connection.get_session() as db:
        for player_id in all_pids:
            # --- Batter side ---
            if player_id in bat_bdl_map:
                bdl_id = bat_bdl_map[player_id]
                bdl_stats = bat_parsed.get(bdl_id)
                if bdl_stats is None:
                    counts["no_bdl_data"] += 1
                else:
                    bdl_g = bdl_stats.get("G") or 0
                    db_g  = bat_db_g.get(player_id) or 0
                    if bdl_g > db_g:
                        try:
                            entry = _build_current_batter_entry(
                                player_id, bdl_id,
                                current_year,
                                bdl_stats=bdl_stats,
                                mlb_debut=bat_debut_map.get(player_id),
                            )
                            if entry is not None and data_service._is_carried_over_batting(
                                    entry, last_year_bats.get(player_id)):
                                counts["already_current"] += 1      # last year's line again
                            elif entry is not None:
                                crud.save_player_seasons(db, player_id, [entry])
                                counts["updated"] += 1
                            else:
                                counts["failed"] += 1
                        except Exception as exc:
                            log.error(f"[catchup] batter {player_id} build/save FAILED: {exc}")
                            counts["failed"] += 1
                    else:
                        counts["already_current"] += 1
            # --- Pitcher side ---
            if player_id in pit_bdl_map:
                bdl_id = pit_bdl_map[player_id]
                bdl_stats = pit_parsed.get(bdl_id)
                if bdl_stats is None:
                    counts["no_bdl_data"] += 1
                else:
                    bdl_g = bdl_stats.get("G") or 0
                    db_g  = pit_db_g.get(player_id) or 0
                    if bdl_g > db_g:
                        try:
                            entry = _build_current_pitcher_entry(
                                player_id, bdl_id,
                                current_year,
                                bdl_stats=bdl_stats,
                                mlb_debut=pit_debut_map.get(player_id),
                            )
                            if entry is not None and data_service._is_carried_over(
                                    entry, last_year_lines.get(player_id)):
                                counts["already_current"] += 1      # last year's line again
                            elif entry is not None:
                                crud.save_pitcher_seasons(db, player_id, [entry])
                                counts["updated"] += 1
                            else:
                                counts["failed"] += 1
                        except Exception as exc:
                            log.error(f"[catchup] pitcher {player_id} build/save FAILED: {exc}")
                            counts["failed"] += 1
                    else:
                        counts["already_current"] += 1
        db.commit()

    _run_dh_catchup()
    log.info(f"[catchup] done: {counts}")
    return {"status": "ok", **counts}


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# CURRENT-SEASON STINT MATERIALISATION (team-scoped leaderboards)
#
# player_season_stints / pitcher_season_stints load from Retrosheet, which
# publishes only AFTER a season ends — so the in-progress year is missing, and
# a team-scoped board (Gap 3) reads a man short his current season (Judge 368
# vs 385). bWAR carries the per-stint TEAM but no counting stats; BDL gives a
# season aggregate that can't be split. The GAMELOGS can: a game's two teams
# are its two distinct `opponent` values, so a player's OWN team is the OTHER
# one — game-level truth that splits a mid-season trade exactly (verified vs
# Retrosheet: Martinez 2017 ARI 29/DET 16, Suarez 2025 ARI 36/SEA 13).
# ---------------------------------------------------------------------------

# A gamelog team is a bWAR-style code (NYY) or a display name ("New York
# Yankees"); map either to a franchise, then to that franchise's era-correct
# RETRO code (NYA) — the vocabulary the stint table + the eventual Retrosheet
# load use, so the (player, year, team) upsert key ALIGNS and overwrites rather
# than duplicating.
_STINT_NAME_TO_FRANCH = {name: fr for fr, name in team_crosswalk.FRANCH_CURRENT_NAME.items()}
# Fallbacks for gamelog team values team_crosswalk doesn't key directly: bWAR/gamelogs
# use "OAK" for the Athletics (crosswalk keys "ATH"); and the gamelogs sometimes carry
# "Los Angeles Angels" where the crosswalk's current name is "…of Anaheim". Any value
# that still maps to nothing is SKIPPED + logged, never written with a bad key.
_STINT_TEAM_FALLBACK = {"OAK": "OAK", "Los Angeles Angels": "ANA"}


def _derived_team_to_retro(raw, year):
    """A gamelog-derived team CODE or NAME -> the franchise's era-correct RETRO code
    for `year` ('NYY' / 'New York Yankees' -> 'NYA'), or None when it maps to neither
    a known code nor a known name (the caller SKIPS + LOGS — never writes a bad key)."""
    if not raw:
        return None
    fr = (_STINT_NAME_TO_FRANCH.get(raw)
          or team_crosswalk.MODERN_CODE_TO_FRANCH.get(raw)
          or _STINT_TEAM_FALLBACK.get(raw))
    if fr is None:
        return None
    segs = team_crosswalk.FRANCH_RETRO_SEGMENTS.get(fr, ())
    if not segs:
        return None
    y = int(year)
    for code, lo, hi in segs:
        if lo <= y <= hi:
            return code
    return segs[-1][0]   # a year past the last segment (the in-progress season) -> latest code


# Batting stint columns summed per game (integers); G = every game appeared in,
# G_batted = the games with a batting line, TB derived.
_STINT_BAT_COLS = ["G", "G_batted", "AB", "R", "H", "doubles", "triples", "HR", "RBI", "BB",
                   "SO", "SB", "CS", "IBB", "HBP", "SF", "SH", "GIDP", "PA"]
# ⚠️ A player's team is "the other team in the game", so each game needs BOTH of its
# teams. Built from the batting logs alone, the 281 early-2026 games whose batting
# lines hold only one side lost that side's batters entirely (the pitching logs have
# both sides of all 281); the pitching query lost 113 games the same way. The union of
# the two logs has exactly two teams for every 2026 game.
# G counts every game a player appeared in — batted, pitched, or both — the
# Retrosheet-era convention; G_batted is the batting-game count. BDL's 2026 season G
# is not consistent about it: for most pitchers it counts every appearance, but for
# most position players who pitched it counts only the games they batted in.
_STINT_BAT_SQL = """
WITH game_team AS (   -- both teams of every game, from BOTH logs
  SELECT game_id, opponent AS team FROM batting_gamelogs WHERE season = :yr
  UNION
  SELECT game_id, opponent AS team FROM pitching_gamelogs WHERE season = :yr
),
appearance AS (   -- every game a player appeared in: batted, pitched, or both
  SELECT player_id, game_id, opponent, game_date, TRUE AS batted
  FROM batting_gamelogs WHERE season = :yr
  UNION ALL
  SELECT player_id, game_id, opponent, game_date, FALSE
  FROM pitching_gamelogs WHERE season = :yr
),
per_game AS (   -- ONE row per (player, game): the other team, and whether he batted
  SELECT a.player_id, a.game_id, MIN(gt.team) AS raw_team, MAX(a.game_date) AS gd,
         bool_or(a.batted) AS batted
  FROM appearance a
  JOIN game_team gt ON gt.game_id = a.game_id AND gt.team <> a.opponent
  GROUP BY a.player_id, a.game_id
),
bat_line AS (   -- that game's batting line, when there is one
  SELECT player_id, game_id,
         MAX("AB") "AB", MAX("R") "R", MAX("H") "H", MAX(doubles) doubles,
         MAX(triples) triples, MAX("HR") "HR", MAX("RBI") "RBI", MAX("BB") "BB",
         MAX("SO") "SO", MAX("SB") "SB", MAX("CS") "CS", MAX("IBB") "IBB",
         MAX("HBP") "HBP", MAX("SF") "SF", MAX("SH") "SH", MAX("GIDP") "GIDP",
         MAX("PA") "PA"
  FROM batting_gamelogs WHERE season = :yr
  GROUP BY player_id, game_id
)
SELECT p.player_id, p.raw_team, min(p.gd) AS first_date, count(*) AS "G",
       count(*) FILTER (WHERE p.batted) AS "G_batted",
       -- Columns in _STINT_BAT_COLS order (read by position). The plain sums are
       -- COALESCEd: a team group with no batting lines at all (a pitcher's
       -- pitching-only games) has nothing to sum and that is 0. A bare SUM
       -- would be NULL and _derive_stints carries NULL as "unknown" into the
       -- whole fold (it blanked Ohtani's Dodgers AB). ⚠️ ACTIVITY RULE:
       -- doubles/triples/SB/CS/IBB/HBP/SF/SH/GIDP/PA can be NULL ("not shipped").
       -- On a game with AB or BB above 0 that makes the stint's value unknown
       -- (NULL); on a no-AB/no-BB game it reads as 0. SB and CS are the exception:
       -- unknown on any batting line since a pinch runner's row has no AB and no BB.
       -- The line must EXIST: a pitching-only game joins none and that is 0.
       COALESCE(sum(b."AB"), 0) "AB",
       COALESCE(sum(b."R"), 0) "R",
       COALESCE(sum(b."H"), 0) "H",
       CASE WHEN bool_or(b.doubles IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b.doubles, 0)) END doubles,
       CASE WHEN bool_or(b.triples IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b.triples, 0)) END triples,
       COALESCE(sum(b."HR"), 0) "HR",
       COALESCE(sum(b."RBI"), 0) "RBI",
       COALESCE(sum(b."BB"), 0) "BB",
       COALESCE(sum(b."SO"), 0) "SO",
       CASE WHEN bool_or(b."SB" IS NULL AND b.player_id IS NOT NULL) THEN NULL ELSE sum(COALESCE(b."SB", 0)) END "SB",
       CASE WHEN bool_or(b."CS" IS NULL AND b.player_id IS NOT NULL) THEN NULL ELSE sum(COALESCE(b."CS", 0)) END "CS",
       CASE WHEN bool_or(b."IBB" IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b."IBB", 0)) END "IBB",
       CASE WHEN bool_or(b."HBP" IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b."HBP", 0)) END "HBP",
       CASE WHEN bool_or(b."SF" IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b."SF", 0)) END "SF",
       CASE WHEN bool_or(b."SH" IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b."SH", 0)) END "SH",
       CASE WHEN bool_or(b."GIDP" IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b."GIDP", 0)) END "GIDP",
       CASE WHEN bool_or(b."PA" IS NULL AND (COALESCE(b."AB", 0) > 0 OR COALESCE(b."BB", 0) > 0)) THEN NULL ELSE sum(COALESCE(b."PA", 0)) END "PA"
FROM per_game p
LEFT JOIN bat_line b ON b.player_id = p.player_id AND b.game_id = p.game_id
GROUP BY p.player_id, p.raw_team
"""

# Pitching: W/L/SV counted from the decision columns (falling back to `result`
# for a row not yet re-parsed); IP summed as OUTS (6.2 = 6⅔) so the
# decimal-innings notation adds up correctly. GS, CG, SHO, GF and BK are summed
# too (the gamelogs carry them since the 2026-10-22 backfill), and BFP, so a
# traded pitcher's club rows can show them; IBB, SH, SF and GIDP aren't in the
# pitching gamelog and stay NULL.
_STINT_PIT_COLS = ["G", "W", "L", "SV", "H", "R", "ER", "BB", "SO", "HR", "HBP", "WP",
                   "GS", "CG", "SHO", "GF", "BK", "BFP", "ip_outs"]
_STINT_PIT_SQL = """
WITH game_team AS (   -- both teams of every game, from BOTH logs (see _STINT_BAT_SQL)
  SELECT game_id, opponent AS team FROM pitching_gamelogs WHERE season = :yr
  UNION
  SELECT game_id, opponent AS team FROM batting_gamelogs WHERE season = :yr
),
per_game AS (
  SELECT g.player_id, g.game_id, MIN(gt.team) AS raw_team, MAX(g.game_date) AS gd,
         MAX(g.result) AS result, MAX(g."IP") AS ip,
         -- decisions from their own columns (a loss is never hidden behind a
         -- hold or a blown save); a row not yet re-parsed has none, so it
         -- falls back to its result string; a game whose decisions balldontlie
         -- didn't ship has neither (NULL) and makes the stint's value unknown
         MAX(COALESCE(g."W", CASE WHEN g.result IS NULL THEN NULL WHEN g.result = 'W' THEN 1 ELSE 0 END)) AS w,
         MAX(COALESCE(g."L", CASE WHEN g.result IS NULL THEN NULL WHEN g.result = 'L' THEN 1 ELSE 0 END)) AS l,
         MAX(COALESCE(g."SV", CASE WHEN g.result IS NULL THEN NULL WHEN g.result = 'S' THEN 1 ELSE 0 END)) AS sv,
         MAX(g."H") "H", MAX(g."R") "R", MAX(g."ER") "ER", MAX(g."BB") "BB",
         MAX(g."SO") "SO", MAX(g."HR") "HR", MAX(g."HBP") "HBP", MAX(g."WP") "WP",
         MAX(g."GS") "GS", MAX(g."CG") "CG", MAX(g."SHO") "SHO", MAX(g."GF") "GF", MAX(g."BK") "BK",
         MAX(g."BFP") "BFP"
  FROM pitching_gamelogs g
  JOIN game_team gt ON gt.game_id = g.game_id AND gt.team <> g.opponent
  WHERE g.season = :yr
  GROUP BY g.player_id, g.game_id
)
SELECT player_id, raw_team, min(gd) AS first_date, count(*) AS "G",
       CASE WHEN bool_or(w IS NULL) THEN NULL ELSE sum(w) END "W",
       CASE WHEN bool_or(l IS NULL) THEN NULL ELSE sum(l) END "L",
       CASE WHEN bool_or(sv IS NULL) THEN NULL ELSE sum(sv) END "SV",
       sum("H") "H", sum("R") "R", sum("ER") "ER", sum("BB") "BB", sum("SO") "SO",
       sum("HR") "HR",
       -- every pitching game is activity: one unknown HBP / WP makes the stint's NULL
       CASE WHEN bool_or("HBP" IS NULL) THEN NULL ELSE sum("HBP") END "HBP",
       CASE WHEN bool_or("WP" IS NULL) THEN NULL ELSE sum("WP") END "WP",
       -- starts, complete games, shutouts, games finished and balks, the same way
       CASE WHEN bool_or("GS" IS NULL) THEN NULL ELSE sum("GS") END "GS",
       CASE WHEN bool_or("CG" IS NULL) THEN NULL ELSE sum("CG") END "CG",
       CASE WHEN bool_or("SHO" IS NULL) THEN NULL ELSE sum("SHO") END "SHO",
       CASE WHEN bool_or("GF" IS NULL) THEN NULL ELSE sum("GF") END "GF",
       CASE WHEN bool_or("BK" IS NULL) THEN NULL ELSE sum("BK") END "BK",
       CASE WHEN bool_or("BFP" IS NULL) THEN NULL ELSE sum("BFP") END "BFP",
       -- "IP" stores thirds as .333 / .667, so outs are IP x 3, rounded
       sum(round(ip * 3))::int AS ip_outs
FROM per_game GROUP BY player_id, raw_team
"""


def _ip_from_outs(outs):
    """Outs -> the stint tables' IP: decimal thirds (.333 / .667), the convention
    the gamelogs, the season tables and the Retrosheet stints all use. Writing
    baseball notation (.1 / .2) here, as this once did, put 6.1 beside 6.333 in
    the same column, and reading the gamelogs' .333 as if it were .3 turned a
    third of an inning into three outs."""
    return round(outs / 3.0, 3)


def _derive_stints(db, year, is_pitch):
    """Run the gamelog derivation, map each derived team to a retro code, and return
    the list of stint row dicts (one per player+franchise) tagged source='nightly'.
    Unmappable teams are skipped and counted in `unmapped`."""
    from sqlalchemy import text as _text
    cols = _STINT_PIT_COLS if is_pitch else _STINT_BAT_COLS
    sql = _STINT_PIT_SQL if is_pitch else _STINT_BAT_SQL
    rows = db.execute(_text(sql), {"yr": year}).fetchall()
    # accumulate by (player, RETRO team) — two raw codes ('NYY'/'New York Yankees')
    # can fold to the same franchise, and their lines must sum, not collide.
    accum: dict = {}      # (pid, retro) -> {"_first": date, col: int}
    unmapped: dict = {}
    for r in rows:
        pid, raw_team, first_date = r[0], r[1], r[2]
        retro = _derived_team_to_retro(raw_team, year)
        if retro is None:
            unmapped[raw_team] = unmapped.get(raw_team, 0) + 1
            continue
        acc = accum.setdefault((pid, retro), {"_first": first_date})
        if first_date is not None and (acc["_first"] is None or first_date < acc["_first"]):
            acc["_first"] = first_date
        for i, c in enumerate(cols):
            # An unknown (NULL) value stays unknown through the fold — never 0.
            v, have = r[3 + i], acc.get(c, 0)
            acc[c] = None if v is None or have is None else have + int(v)
    # assign stint_order per player by first appearance, and build the row dicts
    by_player: dict = {}
    for (pid, retro), acc in accum.items():
        by_player.setdefault(pid, []).append((retro, acc))
    out_rows = []
    for pid, teams in by_player.items():
        teams.sort(key=lambda t: (t[1]["_first"] or datetime.date.max))
        for order, (retro, acc) in enumerate(teams, 1):
            row = {"player_id": pid, "year": year, "team": retro,
                   "stint_order": order, "source": "nightly"}
            if is_pitch:
                outs = acc["ip_outs"]
                row.update({"G": acc["G"], "W": acc["W"], "L": acc["L"], "SV": acc["SV"],
                            "IP": _ip_from_outs(outs),
                            "H": acc["H"], "R": acc["R"], "ER": acc["ER"], "BB": acc["BB"],
                            "SO": acc["SO"], "HR": acc["HR"], "HBP": acc["HBP"], "WP": acc["WP"],
                            "GS": acc["GS"], "CG": acc["CG"], "SHO": acc["SHO"], "GF": acc["GF"],
                            "BK": acc["BK"], "BFP": acc["BFP"]})
            else:
                row.update({c: acc[c] for c in _STINT_BAT_COLS})
                parts = (acc["H"], acc["doubles"], acc["triples"], acc["HR"])
                row["TB"] = None if None in parts else parts[0] + parts[1] + 2 * parts[2] + 3 * parts[3]
            out_rows.append(row)
    return out_rows, unmapped


def _update_stints(current_year: int) -> dict:
    """Materialise the CURRENT-season per-(player, team) stint rows from the gamelogs.
    REPLACES this year's source='nightly' rows (idempotent; never touches Retrosheet
    history), so re-running can't double anything and a mid-season trade lands as
    exactly two rows. Non-fatal for the rest of the nightly."""
    from sqlalchemy import text as _text
    summary = {"bat_written": 0, "pit_written": 0, "unmapped": {}}
    with connection.get_session() as db:
        for is_pitch, tbl in ((False, "player_season_stints"), (True, "pitcher_season_stints")):
            out_rows, unmapped = _derive_stints(db, current_year, is_pitch)
            # REPLACE only this year's nightly rows — Retrosheet history is untouched,
            # and a re-run inserts the same keys (player, year, team) idempotently.
            db.execute(_text(f"DELETE FROM {tbl} WHERE year = :yr AND source = 'nightly'"),
                       {"yr": current_year})
            save = crud.save_pitcher_season_stints if is_pitch else crud.save_player_season_stints
            save(db, out_rows)
            summary["pit_written" if is_pitch else "bat_written"] = len(out_rows)
            for k, v in unmapped.items():
                summary["unmapped"][k] = summary["unmapped"].get(k, 0) + v
        db.commit()
    if summary["unmapped"]:
        log.warning("stint derivation: %d unmapped team value(s) SKIPPED: %s",
                    sum(summary["unmapped"].values()), summary["unmapped"])
    return summary



# The stint tables keep Retrosheet's code for a club; the season tables (and
# team_seasons) keep Lahman's. For a current club the two differ only for the Angels.
_STINT_TO_SEASON_CODE = {"ANA": "LAA"}


def _team_league_changes(db, current_year: int):
    """The changes `_fill_team_league` makes, without making them: ({table: [update dicts]}, summary).
    Kept apart so a dry run (or a one-time backfill plan) computes exactly what the nightly writes."""
    from sqlalchemy import text as _text
    summary = {"team_filled": 0, "league_set": 0, "unplaced": 0}
    changes = {"player_seasons": [], "pitcher_seasons": []}
    team_lg = dict(db.execute(_text(
        "SELECT team_id, league FROM team_seasons WHERE year = :yr AND league IS NOT NULL"),
        {"yr": current_year}).fetchall())
    if not team_lg:
        summary["skipped"] = "no team_seasons rows"
        return changes, summary

    def place(code):
        code = _STINT_TO_SEASON_CODE.get(code, code)
        return code if code in team_lg else None

    last = {}
    for tbl in ("player_season_stints", "pitcher_season_stints"):
        rows = db.execute(_text(
            f"SELECT DISTINCT ON (player_id) player_id, team FROM {tbl} "
            f"WHERE year = :yr ORDER BY player_id, stint_order DESC"), {"yr": current_year}).fetchall()
        last[tbl] = {pid: team for pid, team in rows}

    for tbl, own, other in (("player_seasons", "player_season_stints", "pitcher_season_stints"),
                            ("pitcher_seasons", "pitcher_season_stints", "player_season_stints")):
        for pid, team, league in db.execute(_text(
                f"SELECT player_id, team, league FROM {tbl} WHERE year = :yr ORDER BY player_id"),
                {"yr": current_year}):
            raw = last[own].get(pid) or last[other].get(pid)
            stint = place(raw) if raw else None
            if raw and stint is None:
                summary["unplaced"] += 1
            new_team = stint or team
            lg_club = stint or (team if team in team_lg else None)
            new_league = team_lg.get(lg_club) if lg_club else None
            if new_league is None:
                new_league = league
            if new_team != team or new_league != league:
                changes[tbl].append({"pid": pid, "yr": current_year, "team": new_team, "lg": new_league,
                                     "old_team": team, "old_lg": league})
                summary["team_filled"] += int(new_team != team)
                summary["league_set"] += int(new_league != league)
    return changes, summary


def _fill_team_league(current_year: int) -> dict:
    """Give every CURRENT-season row (player_seasons / pitcher_seasons) a team and a
    league, from our own data. Runs after `_update_stints`.

    Why: until 2026-10-21 the Baseball-Reference WAR download set both every night
    (ecc5a04 removed it). Nothing else writes `league` for the current season, and
    the nightly's own stat upsert never writes `team` or `league`, so a player's
    first row of a season came out with neither — and the AL / NL leaderboard
    filters, WAR and OPS+ / ERA+ all skip a row without them.

      • team: the club of the player's last stint (his last club in the game logs —
        the season row's convention), whenever he has one. A row with no stint yet
        keeps the team the roster sync gave it. (Isaac, option B, 2026-12-01: the
        roster sync no longer relabels a played season with the player's new club;
        a move between seasons shows from Jan 1, on the new season's row.)
      • league: the league of the club he last played for (his last stint; with no
        stint yet, the row's own team). Set when missing or different, so a trade
        across leagues moves it, as the old download did.

    Stints come from the same side's table, else the other side's (a position
    player's pitching row has its club on his batting stints). Writes codes, never
    city names. A club we can't place in team_seasons is skipped, never guessed.
    Non-fatal for the rest of the nightly."""
    from sqlalchemy import text as _text
    with connection.get_session() as db:
        changes, summary = _team_league_changes(db, current_year)
        if summary.get("skipped"):
            log.warning("team/league fill: no team_seasons rows for %d — skipped", current_year)
            return {"team_filled": 0, "league_set": 0, "unplaced": 0}
        for tbl, updates in changes.items():
            if updates:
                db.execute(_text(f"UPDATE {tbl} SET team = :team, league = :lg "
                                 f"WHERE player_id = :pid AND year = :yr"), updates)
        db.commit()
    if summary["unplaced"]:
        log.warning("team/league fill: %d row(s) whose last club isn't in team_seasons %d — left as they were",
                    summary["unplaced"], current_year)
    return summary
