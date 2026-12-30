import os
from contextlib import contextmanager

from sqlalchemy import create_engine, inspect, text
from sqlalchemy.orm import sessionmaker

_DATABASE_URL = os.getenv("DATABASE_URL", "")

# Railway uses the postgres:// scheme; SQLAlchemy requires postgresql://
if _DATABASE_URL.startswith("postgres://"):
    _DATABASE_URL = _DATABASE_URL.replace("postgres://", "postgresql://", 1)

_engine = None
_SessionFactory = None

# ⚠️ NO PARALLEL QUERY ON OUR CONNECTIONS. Postgres gives a parallel query's workers a scratch area in the
# database machine's shared memory, which is small there: several heavy career-leaderboard queries at once
# (right after a deploy, caches cold) filled it, and requests failed with "could not resize shared memory
# segment ... No space left on device" (2026-12-02, after the 1ff1021 deploy). Measured the same day on the
# live database: career top-100 leaderboards ran no slower without it. Applies to the server's requests and
# everything else that uses this engine; the WAR / OPS+ processes open their own connections.
#
# ⚠️ ADDED TO PGOPTIONS, NEVER IN PLACE OF IT. libpq's `options` replaces the environment's PGOPTIONS, and
# PGOPTIONS='-c default_transaction_read_only=on' is the read-only guard on every local check against
# production; replacing it would silently make those checks writable.
_NO_PARALLEL = "-c max_parallel_workers_per_gather=0"

# ⚠️ NO JIT EITHER. The Negro Leagues views make Postgres overestimate small queries, so it compiled each one before
# running it: 165 ms of a 170 ms scan of `players`, every time (2026-12-29). Measured the same day against the live
# database: Hot/Cold 1.4 s -> 0.3 s, a name search half as long, career and all-time leaderboards no slower.
_NO_JIT = "-c jit=off"


def _connect_options() -> str:
    return f"{os.environ.get('PGOPTIONS', '').strip()} {_NO_PARALLEL} {_NO_JIT}".strip()


if _DATABASE_URL:
    _engine = create_engine(_DATABASE_URL, pool_pre_ping=True,
                            connect_args={"options": _connect_options()})
    _SessionFactory = sessionmaker(bind=_engine)


# Called at the end of every init_db() in this process, each returning a short report (api/nel_visibility.py).
AFTER_INIT: list = []


def db_available() -> bool:
    return _engine is not None


@contextmanager
def get_session():
    if _SessionFactory is None:
        raise RuntimeError("DATABASE_URL is not configured")
    session = _SessionFactory()
    try:
        yield session
        session.commit()
    except Exception:
        session.rollback()
        raise
    finally:
        session.close()


# ---------------------------------------------------------------------------
# Bio columns added to existing players + pitchers tables in older deployments.
# Listed (name, SQL type) so we can ALTER TABLE without depending on the ORM.
# ---------------------------------------------------------------------------
_BIO_COLUMNS: list[tuple[str, str]] = [
    ("position",      "VARCHAR"),
    ("bats",          "VARCHAR"),
    ("throws",        "VARCHAR"),
    ("height",        "INTEGER"),
    ("weight",        "INTEGER"),
    ("birth_year",    "INTEGER"),
    ("birth_month",   "INTEGER"),
    ("birth_day",     "INTEGER"),
    ("death_year",    "INTEGER"),
    ("death_month",   "INTEGER"),
    ("death_day",     "INTEGER"),
    ("birth_city",    "VARCHAR"),
    ("birth_state",   "VARCHAR"),
    ("birth_country", "VARCHAR"),
    ("debut",         "VARCHAR"),
    ("final_game",    "VARCHAR"),
    # Hot/cold "heat" — last-N-game form vs season baseline, stamped by
    # the nightly heat phase. On both players + pitchers (two-way players
    # carry an independent rating per side).
    ("heat_score",    "DOUBLE PRECISION"),
    ("heat_tier",     "VARCHAR"),
    ("heat_updated",  "TIMESTAMP"),
    # SP/RP classification for the heat window (pitchers only; the column
    # also lands on `players` since the migration runs on both tables, but
    # the batter side never writes it).
    ("heat_role",     "VARCHAR"),
    # External-system mapping for the BallDontLie API migration.
    # Stamped lazily by `/admin/build-bdl-player-mapping`. Kept on
    # both `players` and `pitchers` because two-way players have a
    # row in each, and both need to resolve to BDL's single player
    # id from either side.
    ("bdl_id",        "INTEGER"),
    # Retrosheet person id (Chadwick key_retro). Added on both players +
    # pitchers (this list runs on both); index created via the model's
    # __table_args__ in init_db() step 3.
    ("retro_id",      "VARCHAR"),
]


_TEAM_SEASONS_NEW_COLUMNS: list[tuple[str, str]] = [
    # BallDontLie's internal team id. Populated by the BDL teams
    # discovery endpoint (`GET /admin/bdl-teams`) and the same id
    # is reused across every season's row for that franchise.
    ("bdl_id",               "INTEGER"),
    ("last_updated",         "TIMESTAMP"),
    # Live standings fields from the MLB Stats API. Boolean columns
    # use Postgres BOOLEAN; SQLite tolerates the same DDL string for
    # local tests since SQLAlchemy maps both.
    ("streak_code",          "VARCHAR"),
    ("last_ten_w",           "INTEGER"),
    ("last_ten_l",           "INTEGER"),
    ("home_w",               "INTEGER"),
    ("home_l",               "INTEGER"),
    ("away_w",               "INTEGER"),
    ("away_l",               "INTEGER"),
    ("games_back",           "VARCHAR"),
    ("wild_card_games_back", "VARCHAR"),
    ("clinch_indicator",     "VARCHAR"),
    ("division_leader",      "BOOLEAN"),
    ("clinched",             "BOOLEAN"),
    ("magic_number",         "VARCHAR"),
    ("elimination_number",   "VARCHAR"),
]

# Stat columns used to score "completeness" when deciding which of two
# duplicate gamelog rows for the same (player_id, game_id) to keep. The
# dedupe path counts NON-NULL values across these columns via Postgres's
# `num_nonnulls()` and keeps the higher-scoring row. Same idea as the
# seasons-table PA / IP quality_col, just over a wider field set since
# gamelogs are sparser per-row.
_BATTING_GAMELOGS_QUALITY_COLUMNS: list[str] = [
    "AB", "R", "H", "doubles", "triples", "HR", "RBI", "BB", "IBB",
    "SO", "SB", "CS", "HBP", "SF", "LOB", "team_score", "opp_score",
]
# Columns added to pitching_gamelogs after its initial creation.
#
# ⚠️ NOT THE SAME THING AS `_PITCHING_GAMELOGS_QUALITY_COLUMNS` BELOW, which is
# a plain list of names used to rank duplicate rows during the dedupe pass.
# `_add_missing_columns` wants (name, sql_type) TUPLES, and pitching_gamelogs
# was not in that loop at all — so adding a column to the model and trusting
# the existing entry would have altered nothing and said nothing, leaving prod
# without the column and every read failing on the first SELECT.
_PITCHING_GAMELOGS_NEW_COLUMNS: list[tuple[str, str]] = [
    ("slot", "INTEGER"),
    ("seq",  "INTEGER"),
    # decisions, one column each (see PitchingGameLog) — nullable, additive
    ("W",   "INTEGER"),
    ("L",   "INTEGER"),
    ("SV",  "INTEGER"),
    ("HLD", "INTEGER"),
    ("BS",  "INTEGER"),
    ("GS",  "INTEGER"),
    # start time, the doubleheader order (see PitchingGameLog.game_start)
    ("game_start", "TIMESTAMPTZ"),
    # balks, complete game, shutout, game finished (see PitchingGameLog)
    ("BK",  "INTEGER"),
    ("CG",  "INTEGER"),
    ("SHO", "INTEGER"),
    ("GF",  "INTEGER"),
    # batters faced (see PitchingGameLog.BFP)
    ("BFP", "INTEGER"),
]

_PITCHING_GAMELOGS_QUALITY_COLUMNS: list[str] = [
    "IP", "H", "R", "ER", "BB", "SO", "HR", "HBP", "WP", "pitches", "strikes",
]

# Columns added to batting_gamelogs after the table's initial creation. The
# MLB Stats API exposes both, but the original schema didn't store them; the
# iOS game-logs table needs them for the IBB/CS columns and for cumulative
# OBP (which uses HBP/SF, already on the table).
_BATTING_GAMELOGS_NEW_COLUMNS: list[tuple[str, str]] = [
    ("IBB", "INTEGER"),
    ("CS",  "INTEGER"),
    # Plate appearances — BDL ships `plate_appearances` per game; we
    # now store it so season PA can be summed for the rate-stat
    # leaderboard qualifier (it was never populated before).
    ("PA",  "INTEGER"),
    # GIDP / SH (sac bunts) — both shipped per-game by BDL `/stats`
    # and the MLB boxscore but absent from season_stats, so storing
    # them per game lets the season-row aggregation recover them.
    ("GIDP", "INTEGER"),
    ("SH",   "INTEGER"),
    # Lineup slot, appearance sequence within the slot, and the game's fielding
    # position — from Retrosheet daybyday. Added here and not only on the model
    # because `create_all` does not touch a table that already exists: without
    # these three lines the deploy would leave prod's batting_gamelogs without
    # the columns and every box-score read would 500 on the first SELECT.
    ("slot", "INTEGER"),
    ("seq",  "INTEGER"),
    ("pos",  "VARCHAR"),
    # start time, the doubleheader order (see BattingGameLog.game_start)
    ("game_start", "TIMESTAMPTZ"),
]

# Columns added to retro_game_info AFTER its first deploy. Empty today because
# the table is new — `create_all` builds it complete, attendance and umpires
# included. The list exists so the next column added has an obvious home:
# `create_all` never alters a table that already exists, so a column added to
# the model alone reaches dev and not prod.
# Batting order, position and appearance order on the Retrosheet postseason
# lines, so a past postseason box score lists its lineup (2026-10-29).
_POSTSEASON_BATTING_GAMELOGS_NEW_COLUMNS: list[tuple[str, str]] = [
    ("slot", "INTEGER"),
    ("seq",  "INTEGER"),
    ("pos",  "VARCHAR"),
]

_POSTSEASON_PITCHING_GAMELOGS_NEW_COLUMNS: list[tuple[str, str]] = [
    ("slot", "INTEGER"),
    ("seq",  "INTEGER"),
    # pitch count, from the event files (see PostseasonPitchingGameLog)
    ("pitches", "INTEGER"),
]

_RETRO_GAME_INFO_NEW_COLUMNS: list[tuple[str, str]] = [
]

# prompt_version added to ask_log so the translation cache can be keyed by the
# prompt that produced each row (a prompt change invalidates older translations).
_ASK_LOG_NEW_COLUMNS: list[tuple[str, str]] = [
    ("prompt_version", "VARCHAR"),
]

# Extended counting stats added to player_seasons / pitcher_seasons in the
# stat-coverage expansion. Listed here so existing prod tables get them via
# ALTER TABLE on the next init_db() (lifespan / /admin/migrate / bulk-load).
_PLAYER_SEASONS_NEW_COLUMNS: list[tuple[str, str]] = [
    ("IBB",          "INTEGER"),
    ("HBP",          "INTEGER"),
    ("SF",           "INTEGER"),
    ("SH",           "INTEGER"),
    ("GIDP",         "INTEGER"),
    ("TB",           "INTEGER"),
    # Games with a batting event; G is every appearance. See PlayerSeason.G_batted.
    ("G_batted",     "INTEGER"),
    # Stamped by save_player_seasons. iOS uses it to decide which
    # box-score lines need overlaying — anything started after this
    # ts isn't in the row yet, anything before is already counted.
    ("last_updated", "TIMESTAMP"),
    # Row-level provenance for the raw counting stats
    # ('retrosheet' | 'bdl' | 'lahman'); see PlayerSeason.source.
    ("source",       "VARCHAR"),
]
_PITCHER_SEASONS_NEW_COLUMNS: list[tuple[str, str]] = [
    ("CG",           "INTEGER"),
    ("SHO",          "INTEGER"),
    ("SV",           "INTEGER"),
    ("H",            "INTEGER"),
    ("ER",           "INTEGER"),
    ("R",            "INTEGER"),
    ("BAOpp",        "FLOAT"),
    ("IBB",          "INTEGER"),
    ("WP",           "INTEGER"),
    ("HBP",          "INTEGER"),
    ("BK",           "INTEGER"),
    ("BFP",          "INTEGER"),
    ("GF",           "INTEGER"),
    ("SH",           "INTEGER"),
    ("SF",           "INTEGER"),
    ("GIDP",         "INTEGER"),
    ("last_updated", "TIMESTAMP"),
    # Row-level provenance for the raw counting stats
    # ('retrosheet' | 'bdl' | 'lahman'); see PitcherSeason.source.
    ("source",       "VARCHAR"),
]


def _add_missing_columns(table_name: str, columns: list[tuple[str, str]]) -> list[str]:
    """ALTER TABLE ADD COLUMN for any of the given columns not yet present.

    Identifiers are double-quoted so Postgres preserves their exact case (it
    folds unquoted identifiers to lowercase, which produced the case-mismatch
    bug between buggy lowercase columns and the SQLAlchemy model's quoted
    names). The existence check is case-INSENSITIVE so we don't try to add
    "IBB" when a buggy lowercase "ibb" is already present — the rename
    migration handles those.

    Postgres uses ADD COLUMN IF NOT EXISTS (safe under concurrent migrations).
    Other dialects (SQLite for local tests) just rely on the case-insensitive
    pre-check. Returns the list of column names actually added.
    """
    inspector = inspect(_engine)
    if table_name not in inspector.get_table_names():
        return []
    existing_names = {c["name"] for c in inspector.get_columns(table_name)}
    existing_lower = {n.lower() for n in existing_names}
    dialect = _engine.dialect.name

    added: list[str] = []
    with _engine.begin() as conn:
        for col_name, col_type in columns:
            if col_name.lower() in existing_lower:
                continue
            if dialect == "postgresql":
                conn.execute(text(
                    f'ALTER TABLE {table_name} ADD COLUMN IF NOT EXISTS "{col_name}" {col_type}'
                ))
            else:
                conn.execute(text(
                    f'ALTER TABLE {table_name} ADD COLUMN "{col_name}" {col_type}'
                ))
            added.append(col_name)
    return added


# ---------------------------------------------------------------------------
# One-time rename migration: fix the case-folding bug
# ---------------------------------------------------------------------------
# Earlier _add_missing_columns versions emitted unquoted ALTER TABLE
# statements, so Postgres folded the new columns to lowercase. The
# SQLAlchemy models expect proper case (e.g. "IBB"). This rename brings
# the physical schema back in line with the ORM.
_LOWERCASE_TO_PROPER_RENAMES: dict[str, list[tuple[str, str]]] = {
    "player_seasons": [
        ("ibb",  "IBB"),
        ("hbp",  "HBP"),
        ("sf",   "SF"),
        ("sh",   "SH"),
        ("gidp", "GIDP"),
    ],
    "pitcher_seasons": [
        ("cg",    "CG"),
        ("sho",   "SHO"),
        ("sv",    "SV"),
        ("h",     "H"),
        ("er",    "ER"),
        ("r",     "R"),
        ("baopp", "BAOpp"),
        ("ibb",   "IBB"),
        ("wp",    "WP"),
        ("hbp",   "HBP"),
        ("bk",    "BK"),
        ("bfp",   "BFP"),
        ("gf",    "GF"),
        ("sh",    "SH"),
        ("sf",    "SF"),
        ("gidp",  "GIDP"),
    ],
}


def rename_lowercase_columns() -> dict:
    """One-time fix: rename lowercase columns (created by the buggy unquoted
    ALTER) back to the proper case that the SQLAlchemy model expects.

    Idempotent and safe to re-run:
      • If the lowercase column is gone, skip (already renamed).
      • If both lowercase and proper-case columns exist, skip (manual review
        — shouldn't happen but worth flagging).
      • If only the lowercase column exists, RENAME COLUMN it.

    Returns {table → list of "old→new"} for what actually changed, plus a
    parallel "skipped" map explaining the no-ops.
    """
    summary: dict = {
        "renamed":           {},
        "skipped":           {},
        "skipped_no_engine": False,
    }
    if _engine is None:
        summary["skipped_no_engine"] = True
        return summary

    inspector = inspect(_engine)
    dialect = _engine.dialect.name

    for table_name, renames in _LOWERCASE_TO_PROPER_RENAMES.items():
        if table_name not in inspector.get_table_names():
            summary["skipped"].setdefault(table_name, []).append(
                f"(table {table_name!r} does not exist)"
            )
            continue
        existing = {c["name"] for c in inspector.get_columns(table_name)}
        renamed: list[str] = []
        skipped: list[str] = []

        with _engine.begin() as conn:
            for old, new in renames:
                old_present = old in existing
                new_present = new in existing
                if not old_present and not new_present:
                    skipped.append(f"{old}→{new} (neither column exists)")
                    continue
                if not old_present and new_present:
                    skipped.append(f"{old}→{new} (already proper case)")
                    continue
                if old_present and new_present:
                    skipped.append(
                        f"{old}→{new} (BOTH exist — manual review needed)"
                    )
                    continue
                # old_present and not new_present → safe to rename
                if dialect == "postgresql":
                    conn.execute(text(
                        f'ALTER TABLE {table_name} RENAME COLUMN {old} TO "{new}"'
                    ))
                else:
                    # SQLite: 3.25+ supports RENAME COLUMN; quoting works the same.
                    conn.execute(text(
                        f'ALTER TABLE {table_name} RENAME COLUMN {old} TO "{new}"'
                    ))
                renamed.append(f"{old}→{new}")

        if renamed:
            summary["renamed"][table_name] = renamed
        if skipped:
            summary["skipped"][table_name] = skipped

    return summary


def init_db() -> dict:
    """Create missing tables/indexes and add any new bio columns to existing
    players + pitchers tables. Returns a summary of what changed so callers
    (e.g. POST /admin/migrate) can report it.

    Safe to re-run — uses checkfirst=True for tables/indexes and ADD COLUMN
    IF NOT EXISTS (Postgres) / inspector-based skip (SQLite) for columns.
    """
    summary: dict = {
        "tables_created":    [],
        "columns_added":     {},
        "indexes_created":   [],
        "skipped_no_engine": False,
    }
    if _engine is None:
        summary["skipped_no_engine"] = True
        return summary

    from .models import (
        Base, BattingGameLog, Pitcher, PitchingGameLog, Player, TeamSeason,
    )

    # 1. Create missing tables. create_all already does checkfirst=True; we
    #    snapshot table names before/after to report what was actually created.
    inspector = inspect(_engine)
    before = set(inspector.get_table_names())
    Base.metadata.create_all(_engine, checkfirst=True)
    after = set(inspect(_engine).get_table_names())
    summary["tables_created"] = sorted(after - before)

    # 2. ALTER TABLE for any missing columns added in earlier expansions.
    for tbl_name in ("players", "pitchers"):
        added = _add_missing_columns(tbl_name, _BIO_COLUMNS)
        if added:
            summary["columns_added"][tbl_name] = added
    for tbl_name, cols in (
        ("team_seasons",      _TEAM_SEASONS_NEW_COLUMNS),
        ("player_seasons",    _PLAYER_SEASONS_NEW_COLUMNS),
        ("player_season_stints", [("G_batted", "INTEGER")]),
        ("pitcher_seasons",   _PITCHER_SEASONS_NEW_COLUMNS),
        ("batting_gamelogs",  _BATTING_GAMELOGS_NEW_COLUMNS),
        # The staging twin takes the same ALTER: if the table already exists in
        # prod, `create_all` skips it and the retro ingest pointed at staging
        # would insert columns that aren't there.
        ("staging_batting_gamelogs", _BATTING_GAMELOGS_NEW_COLUMNS),
        ("pitching_gamelogs", _PITCHING_GAMELOGS_NEW_COLUMNS),
        ("staging_pitching_gamelogs", _PITCHING_GAMELOGS_NEW_COLUMNS),
        ("retro_game_info",   _RETRO_GAME_INFO_NEW_COLUMNS),
        ("postseason_batting_gamelogs",  _POSTSEASON_BATTING_GAMELOGS_NEW_COLUMNS),
        ("postseason_pitching_gamelogs", _POSTSEASON_PITCHING_GAMELOGS_NEW_COLUMNS),
        ("ask_log",           _ASK_LOG_NEW_COLUMNS),
        # game_unit_leaderboard.role tags bat vs pit rows; ADD COLUMN … DEFAULT
        # 'bat' backfills existing (batting-only) rows to 'bat'.
        ("game_unit_leaderboard", [("role", "VARCHAR DEFAULT 'bat'")]),
    ):
        added = _add_missing_columns(tbl_name, cols)
        if added:
            summary["columns_added"][tbl_name] = added

    # 3. Indexes on tables that were already present in older deployments.
    #    create_all only adds indexes for newly-created tables, so explicit
    #    create-with-checkfirst is needed for the rest.
    for tbl in (Player, Pitcher, TeamSeason, BattingGameLog, PitchingGameLog):
        for idx in tbl.__table__.indexes:
            idx.create(bind=_engine, checkfirst=True)
            summary["indexes_created"].append(idx.name)

    # 4. One-time backfills for derived columns. Each helper is
    #    idempotent — it only touches rows whose derived column is
    #    NULL but whose inputs are present. Safe to call on every
    #    deploy; once the historical rows are filled it's a no-op.
    tb_filled = _backfill_player_seasons_tb()
    if tb_filled:
        summary.setdefault("backfilled", {})["player_seasons.TB"] = tb_filled

    # 5. Historical (player_id, year) duplicate cleanup + composite PK
    #    enforcement. Pre-PK ingestions could write duplicate season
    #    rows for the same player-year; the leaderboard then surfaced
    #    them as repeat entries. Dedupe first (Postgres can't add a PK
    #    over an indexed-pair that has duplicates), then add the PK so
    #    future ingestion writes via INSERT ... ON CONFLICT can't
    #    reintroduce them.
    for tbl_name, qual_col in (("player_seasons", "PA"), ("pitcher_seasons", "IP")):
        removed = _dedupe_season_duplicates(tbl_name, qual_col)
        if removed:
            summary.setdefault("deduped", {})[tbl_name] = removed
        added_pk = _ensure_seasons_primary_key(tbl_name)
        if added_pk:
            summary.setdefault("pks_added", []).append(tbl_name)

    # 6. Same dedupe + PK-enforcement dance for the gamelog tables.
    #    The model defines a composite (player_id, game_id) PK, but
    #    historical deployments that pre-date it stored duplicate
    #    rows under different ingest paths (MLB Stats API gamePks
    #    vs. BDL game ids for the same logical game). Without the
    #    PK, `db.merge()` writes through cleanly but pre-existing
    #    duplicates stay.
    for tbl_name, quality_cols in (
        ("batting_gamelogs",  _BATTING_GAMELOGS_QUALITY_COLUMNS),
        ("pitching_gamelogs", _PITCHING_GAMELOGS_QUALITY_COLUMNS),
    ):
        # Report-only at deploy time: no schedule evidence, so nothing is
        # deleted (see dedupe_gamelog_duplicates).
        found = dedupe_gamelog_duplicates(tbl_name, quality_cols)
        if found["candidates"]:
            summary.setdefault("dedup_candidates", {})[tbl_name] = found["candidates"]
        added_pk = _ensure_gamelog_primary_key(tbl_name)
        if added_pk:
            summary.setdefault("pks_added", []).append(tbl_name)

    # After any column change: e.g. the Negro Leagues views (api/nel_visibility.py) remake themselves to match.
    for hook in AFTER_INIT:
        summary.setdefault("after_init", []).append(hook())

    return summary


def _dedupe_season_duplicates(table: str, quality_col: str) -> int:
    """Delete duplicate (player_id, year) rows from `table`, keeping
    the row with the highest `quality_col` (PA for batters, IP for
    pitchers) — that's the most-complete stat row when an old ingest
    wrote both a per-stint and a season-total version. Ties broken
    deterministically by Postgres ctid so the operation is repeatable.

    Postgres-only — relies on ctid + ROW_NUMBER. SQLite skips
    (the local dev DB rarely accumulates duplicates and lacks
    the same physical-row identifier).
    """
    if _engine is None or _engine.dialect.name != "postgresql":
        return 0
    inspector = inspect(_engine)
    if table not in inspector.get_table_names():
        return 0
    columns = {c["name"] for c in inspector.get_columns(table)}
    if quality_col not in columns or "player_id" not in columns or "year" not in columns:
        return 0
    sql = text(f"""
        WITH ranked AS (
            SELECT ctid,
                   ROW_NUMBER() OVER (
                       PARTITION BY player_id, year
                       ORDER BY COALESCE("{quality_col}", -1) DESC, ctid ASC
                   ) AS rn
            FROM {table}
        )
        DELETE FROM {table} t
        USING ranked r
        WHERE t.ctid = r.ctid
          AND r.rn > 1
    """)
    with _engine.begin() as conn:
        result = conn.execute(sql)
        return result.rowcount or 0


def _ensure_seasons_primary_key(table: str) -> bool:
    """Make (player_id, year) the PK on `table` if it isn't already.
    Caller is responsible for deduping first — `ALTER TABLE … ADD
    PRIMARY KEY` fails on duplicate rows.

    Postgres-only. Returns True if a new PK was added, False when the
    correct PK was already present, the table doesn't exist, or the
    dialect doesn't support the migration. If a DIFFERENT PK is already
    in place we leave it alone — re-keying a populated table is too
    risky to do silently.
    """
    if _engine is None or _engine.dialect.name != "postgresql":
        return False
    inspector = inspect(_engine)
    if table not in inspector.get_table_names():
        return False
    pk = inspector.get_pk_constraint(table) or {}
    pk_cols = set(pk.get("constrained_columns") or [])
    if pk_cols == {"player_id", "year"}:
        return False
    if pk_cols:
        # An unexpected PK shape — bail loudly via the no-op return.
        # Operator intervention required; we're not going to drop a
        # PK we didn't put there.
        return False
    with _engine.begin() as conn:
        conn.execute(text(
            f'ALTER TABLE {table} ADD PRIMARY KEY (player_id, year)'
        ))
    return True


def single_game_team_dates(games: list[dict]) -> set[tuple[str, str]]:
    """{(Eastern date, team abbreviation or full name)} for every team that played exactly
    ONE game that day, from balldontlie /games rows — the evidence
    `dedupe_gamelog_duplicates` needs before it may delete anything. A team
    with a doubleheader that day is never in the set."""
    from zoneinfo import ZoneInfo
    import datetime as _dt
    eastern = ZoneInfo("America/New_York")
    counts: dict[tuple[str, str], set] = {}
    for g in games:
        try:
            day = _dt.datetime.fromisoformat(g["date"].replace("Z", "+00:00")).astimezone(eastern).date().isoformat()
        except (KeyError, ValueError, AttributeError):
            continue
        if g.get("status") in ("STATUS_POSTPONED", "STATUS_CANCELED", "STATUS_CANCELLED"):
            continue
        for side in ("home_team", "away_team"):
            team = g.get(side) or {}
            # Our opponent column holds full names before 2026-05-19 and
            # abbreviations after, so the evidence answers to both.
            for name in {team.get("abbreviation"), team.get("display_name")} - {None}:
                counts.setdefault((day, name), set()).add(g.get("id"))
    return {k for k, ids in counts.items() if len(ids) == 1}


def dedupe_gamelog_duplicates(table: str, quality_columns: list[str],
                              single_game_dates: set | None = None) -> dict:
    """Remove the same game stored twice for one player — once under a legacy
    MLB gamePk (below 1,000,000) and once under a balldontlie id — keeping the
    row with the most non-NULL stat columns. Returns {"candidates", "deleted",
    "candidate_dates"}.

    ⚠️ IT MUST NEVER DELETE A DOUBLEHEADER GAME, and it once did: it used to
    collapse every same-day pair whose smallest id was a gamePk, which deleted
    three real second games in 2026 (Collins 04-04, Kayfus 04-05, Shugart
    04-30). So now:

      • Only a player-day holding EXACTLY two rows, one gamePk and one
        balldontlie id, is a candidate. Two gamePks, two balldontlie ids, or
        three rows are different games and are never touched.
      • A candidate is deleted only with evidence: `single_game_dates`, built
        by `single_game_team_dates` from balldontlie's schedule, must show the
        balldontlie row's opponent played exactly one game that day, so the
        two rows can only be the same game. Without that evidence (the
        deploy-time call passes none) nothing is deleted; the candidates are
        only counted, for the log. Everything else that dedups goes through
        main._dedupe_gamelogs_with_evidence, which fetches the schedule.

    Only purely numeric game ids are considered; Retrosheet ids never are.
    Postgres-only (`num_nonnulls`, `~`); elsewhere it reports nothing.
    """
    empty = {"candidates": 0, "deleted": 0, "candidate_dates": []}
    if _engine is None or _engine.dialect.name != "postgresql":
        return empty
    inspector = inspect(_engine)
    if table not in inspector.get_table_names():
        return empty
    columns = {c["name"] for c in inspector.get_columns(table)}
    if not {"player_id", "game_id", "game_date", "opponent"} <= columns:
        return empty
    relevant = [c for c in quality_columns if c in columns]
    quality_expr = (
        "num_nonnulls(" + ", ".join(f'"{c}"' for c in relevant) + ")"
        if relevant else "0"
    )
    find = text(f"""
        WITH pairs AS (
            SELECT player_id, game_date
            FROM {table}
            WHERE game_id ~ '^[0-9]+$'
            GROUP BY player_id, game_date
            HAVING count(*) = 2
               AND min(CAST(game_id AS BIGINT)) <  1000000
               AND max(CAST(game_id AS BIGINT)) >= 1000000
        )
        SELECT t.player_id, t.game_date, t.game_id, t.opponent, {quality_expr} AS quality
        FROM {table} t JOIN pairs p USING (player_id, game_date)
        WHERE t.game_id ~ '^[0-9]+$'
        ORDER BY t.player_id, t.game_date, t.game_id
    """)
    with _engine.begin() as conn:
        rows = conn.execute(find).fetchall()
        by_day: dict = {}
        for r in rows:
            by_day.setdefault((r.player_id, r.game_date), []).append(r)
        doomed = []
        for (pid, day), pair in by_day.items():
            legacy = next(r for r in pair if int(r.game_id) < 1_000_000)
            bdl = next(r for r in pair if int(r.game_id) >= 1_000_000)
            if single_game_dates is None or (str(day), bdl.opponent) not in single_game_dates:
                continue                       # no evidence it's one game: keep both
            loser = legacy if bdl.quality >= legacy.quality else bdl
            doomed.append((pid, loser.game_id))
        for pid, gid in doomed:
            n = conn.execute(text(f"DELETE FROM {table} WHERE player_id = :p AND game_id = :g"),
                             {"p": pid, "g": gid}).rowcount
            if n != 1:
                raise RuntimeError(f"dedupe {table}: expected to delete 1 row for {pid}/{gid}, got {n}")
        return {"candidates": len(by_day), "deleted": len(doomed),
                "candidate_dates": sorted({str(day) for (_, day) in by_day})}


def _ensure_gamelog_primary_key(table: str) -> bool:
    """Make `(player_id, game_id)` the PK on `table` if it isn't
    already. Caller is responsible for deduping first.

    Postgres-only. Returns True if a new PK was added, False if the
    correct PK was already present, the table is missing, or a
    different PK is in place (operator intervention required —
    we won't drop a PK we didn't create).
    """
    if _engine is None or _engine.dialect.name != "postgresql":
        return False
    inspector = inspect(_engine)
    if table not in inspector.get_table_names():
        return False
    pk = inspector.get_pk_constraint(table) or {}
    pk_cols = set(pk.get("constrained_columns") or [])
    if pk_cols == {"player_id", "game_id"}:
        return False
    if pk_cols:
        return False
    with _engine.begin() as conn:
        conn.execute(text(
            f'ALTER TABLE {table} ADD PRIMARY KEY (player_id, game_id)'
        ))
    return True


def _backfill_player_seasons_tb() -> int:
    """Fill player_seasons.TB for rows where it's NULL but H is known.
    TB = H + 2·doubles + 3·triples + 4·HR (formula expressed with the
    canonical "singles + 2·2B + 3·3B + 4·HR" identity:
    H - 2B - 3B - HR + 2·2B + 3·3B + 4·HR = H + 2B + 2·3B + 3·HR).
    Returns the number of rows updated. Idempotent — re-runs do
    nothing once TB is populated everywhere.
    """
    if _engine is None:
        return 0
    inspector = inspect(_engine)
    if "player_seasons" not in inspector.get_table_names():
        return 0
    columns = {c["name"] for c in inspector.get_columns("player_seasons")}
    if "TB" not in columns:
        return 0
    # Postgres + SQLite both accept this UPDATE; quoting "TB" /
    # "doubles" / "triples" / "HR" is required so Postgres preserves
    # the mixed case (init_db ALTER TABLE writes them quoted, and the
    # SQLAlchemy model expects them that way).
    sql = text("""
        UPDATE player_seasons
           SET "TB" = COALESCE("H", 0)
                    + COALESCE("doubles", 0)
                    + 2 * COALESCE("triples", 0)
                    + 3 * COALESCE("HR", 0)
         WHERE "TB" IS NULL
           AND "H" IS NOT NULL
    """)
    with _engine.begin() as conn:
        result = conn.execute(sql)
        return result.rowcount or 0
