import datetime
import re
import unicodedata
from typing import Optional

from sqlalchemy import exists, func, or_
from sqlalchemy import text as _sa_text
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.orm import Session

from .models import (
    BattingGameLog,
    Pitcher,
    PitcherSeason,
    PitchingGameLog,
    Player,
    PlayerAllstar,
    PlayerAward,
    PlayerAwardShare,
    PlayerFielding,
    PlayerHof,
    PitcherSeasonStint,
    PlayerPostseasonBatting,
    PlayerPostseasonPitching,
    PlayerSeason,
    PlayerSeasonStint,
    SeriesPost,
    TeamSeason,
)


def _upsert_season(db: Session, model, row: dict) -> None:
    """Insert-or-update one season row keyed on the table's composite
    PK (player_id, year). PostgreSQL gets the native atomic
    ``INSERT ... ON CONFLICT (player_id, year) DO UPDATE SET …`` —
    cheap, concurrent-safe, and won't produce duplicates even under
    parallel ingest. SQLite falls back to ``db.merge()`` (SELECT-then-
    UPDATE/INSERT) since the older SQLite versions in CI don't have
    ON CONFLICT in the same SQLAlchemy form.

    `row` must contain `player_id` and `year`; every other key in the
    dict becomes part of the SET clause. The PK columns are excluded
    from the SET so we don't try to overwrite themselves with the same
    values (Postgres accepts it, but the resulting NOOP update is
    wasted work)."""
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        stmt = pg_insert(model).values(**row)
        update_cols = {
            k: stmt.excluded[k]
            for k in row.keys()
            if k not in ("player_id", "year")
        }
        # No non-PK columns means there's nothing to update on
        # conflict — just skip writing the duplicate row entirely.
        if update_cols:
            stmt = stmt.on_conflict_do_update(
                index_elements=["player_id", "year"],
                set_=update_cols,
            )
        else:
            stmt = stmt.on_conflict_do_nothing(
                index_elements=["player_id", "year"],
            )
        db.execute(stmt)
    else:
        db.merge(model(**row))


# ---------------------------------------------------------------------------
# Players (batters)
# ---------------------------------------------------------------------------

def get_player(db: Session, player_id: int) -> Player | None:
    return db.get(Player, player_id)


def save_player(db: Session, player_info: dict) -> None:
    """Insert or update a player row, never overwriting existing non-null fields with null."""
    existing = db.get(Player, player_info["player_id"])
    if existing is None:
        db.add(Player(**player_info))
    else:
        for field, value in player_info.items():
            if field != "player_id" and value is not None:
                setattr(existing, field, value)


SEARCH_LIMIT = 50


# Name search ignores accents, periods, apostrophes (straight or curly), hyphens and the space
# between initials, on both sides: "Ronald Acuna" finds Acuña, "José Ramírez" finds Jose Ramirez,
# "J.D." / "JD" / "J. D." are one name, and an iPhone's curly ’ finds O'Neill. For MATCHING only —
# a stored name is never changed. Postgres does its side with translate() and regexp_replace(), so
# no extension is needed; `normalize_name` must do exactly the same to the query.
_FOLD = {"ø": "o", "ł": "l", "đ": "d", "ð": "d", "ı": "i"}
for _cp in (*range(0xC0, 0x180), *range(0x1E00, 0x1F00)):
    _base = unicodedata.normalize("NFKD", chr(_cp).lower())[0]
    if _base.isascii() and _base.isalpha():
        _FOLD[chr(_cp)] = _base
_FOLD["-"] = _FOLD["\u2010"] = _FOLD["\u2011"] = _FOLD["\u2013"] = " "
_DROPPED = ".'\u2019\u2018\u02bc`"
_FOLD_FROM = "".join(_FOLD) + _DROPPED      # translate() deletes a character with no counterpart
_FOLD_TO = "".join(_FOLD.values())
_INITIALS = r"\m([a-z]) (?=[a-z]( |$))"      # "j d martinez" -> "jd martinez"


def normalize_name(name: str) -> str:
    """The query's side of the search match (see _FOLD)."""
    # NFC first: an "é" typed as e + combining accent is one character in the table.
    s = unicodedata.normalize("NFC", name).lower()
    s = "".join(_FOLD.get(c, "" if c in _DROPPED else c) for c in s)
    return re.sub(r"\b([a-z]) (?=[a-z]( |$))", r"\1", " ".join(s.split()))


def _normalized(col):
    """The stored name's side: the same folding, in SQL."""
    return func.regexp_replace(func.translate(func.lower(col), _FOLD_FROM, _FOLD_TO), _INITIALS, r"\1", "g")


def _search_terms(name: str) -> list[str]:
    """The words of a name query long enough to filter on (2+ characters), with LIKE's own
    wildcards escaped. One-letter words are dropped (initials are joined first: "A J" is "aj") — and a query made only of them
    has no terms, so it matches nobody rather than every player in the database."""
    # Name suffixes are dropped too: our names carry none ("Ken Griffey"), so "Ken Griffey Jr"
    # required a "Jr" no row has and found nobody.
    suffixes = {"jr", "sr", "ii", "iii", "iv"}
    return [p.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
            for p in normalize_name(name).split() if len(p) > 1 and p.lower() not in suffixes]


ACTIVE_BOOST = 25          # career WAR points added for a player who played in the current season


def search_bio_ranked(db: Session, model, name: str, limit: int = SEARCH_LIMIT, *,
                      war_version: Optional[str] = None, active_season: Optional[int] = None) -> list[tuple]:
    """[(row, rank_key)] for a name search on one bio table, best first, at most `limit`.

    Every word must appear in the name. Ranked IN THE DATABASE, before any per-player work:
      1. the whole name equals the query (a full-name query only),
      2. a word of the name starts with the query's first word ("jo" → "Joe", "Jose", "Johnson"
         before "Bojo"),
      3. career WAR, plus ACTIVE_BOOST for a player who played in `active_season`, or who played the season
         before it and isn't retired (`mlb_last_season` NULL) — people mostly search for the better-known
         players (Isaac, 2026-12-01): "mike" → Trout, Schmidt, Mussina, Piazza; the boost keeps today's players
         in sight ("juan" → Soto before Marichal). The season before counts because from Opening Day
         `active_season` is the new year: each man lost the boost until his own first game,
      4. the latest season with games, then the name.
    A player with no season and no balldontlie id is left out: his page would be empty.
    `war_version` is the war_seasons version the API serves (war_source.active_version); None = the
    stored WAR columns.
    The unranked search returned every match in no order — "jo" matched 1,877 players and took 18 s,
    because each one then cost several more queries."""
    terms = _search_terms(name)
    if not terms:
        return []
    q = db.query(model)
    folded = _normalized(model.name)
    # A man with no season at all has an empty page (37 of them, mostly names from the hidden Negro
    # Leagues), so he isn't offered. A current player keeps his place before his first game.
    q = q.filter(or_(model.bdl_id.isnot(None),
                     exists().where(PlayerSeason.player_id == model.player_id),
                     exists().where(PitcherSeason.player_id == model.player_id)))
    for t in terms:
        q = q.filter(folded.like(f"%{t}%", escape="\\"))
    first = terms[0]
    # Exact only for a full name (2+ words): a one-word "smith" equalling a record known only as
    # "Smith" put old one-name rows above every Smith anyone means.
    from sqlalchemy import false
    exact = (folded == normalize_name(name)) if len(terms) >= 2 else false()
    starts = or_(folded.like(f"{first}%", escape="\\"), folded.like(f"% {first}%", escape="\\"))
    from sqlalchemy import case, literal_column
    t = model.__tablename__
    # The latest season with games, batting or pitching (a correlated subquery on the bio row).
    latest_sql = ("(SELECT max(s.year) FROM (SELECT year FROM player_seasons WHERE player_id = {t}.player_id AND \"G\" > 0 "
                  "UNION ALL SELECT year FROM pitcher_seasons WHERE player_id = {t}.player_id AND \"G\" > 0) s)").format(t=t)
    # Career WAR, both roles: the served war_seasons version, else the stored columns.
    if war_version and re.fullmatch(r"[A-Za-z0-9_.-]+", war_version):
        war_sql = ("(SELECT coalesce(sum(war), 0) FROM war_seasons WHERE player_id = {t}.player_id "
                   "AND method_version = '{v}')").format(t=t, v=war_version)
    else:
        war_sql = ("((SELECT coalesce(sum(\"WAR\"), 0) FROM player_seasons WHERE player_id = {t}.player_id) + "
                   "(SELECT coalesce(sum(\"WAR\"), 0) FROM pitcher_seasons WHERE player_id = {t}.player_id))").format(t=t)
    boost = (" + CASE WHEN {l} >= {a} OR ({l} = {a} - 1 AND {t}.mlb_last_season IS NULL) THEN {b} ELSE 0 END"
             .format(l=latest_sql, a=int(active_season), b=ACTIVE_BOOST, t=t)
             if active_season else "")
    latest_col = literal_column(latest_sql)
    score_col = literal_column("(" + war_sql + boost + ")")
    rows = (q.add_columns(case((exact, 0), else_=1), case((starts, 0), else_=1), score_col, latest_col)
             .order_by(case((exact, 0), else_=1), case((starts, 0), else_=1),
                       score_col.desc().nulls_last(), latest_col.desc().nulls_last(), model.name)
             .limit(limit).all())
    return [(r[0], (r[1], r[2], -float(r[3] or 0), -(r[4] or 0), r[0].name or "")) for r in rows]


def search_players_by_name(db: Session, name: str) -> list[Player]:
    """Case-insensitive name search, best first (see search_bio_ranked)."""
    return [r for r, _ in search_bio_ranked(db, Player, name)]


def get_player_seasons(db: Session, player_id: int) -> list[PlayerSeason]:
    return db.query(PlayerSeason).filter(PlayerSeason.player_id == player_id).all()


def save_player_seasons(db: Session, player_id: int, seasons: list[dict]) -> None:
    """Upsert batting season rows for one player. Uses PG-native
    ON CONFLICT (player_id, year) DO UPDATE so concurrent ingests can't
    produce duplicate (player_id, year) rows — the historical bug that
    surfaced "Sosa 1998" three times in the All-Time HR leaderboard.

    Stamps last_updated=utcnow() on every saved row so the iOS
    live-stats overlay can compare game start times against this
    timestamp to decide whether a game is already in the DB."""
    now = datetime.datetime.utcnow()
    for season in seasons:
        _upsert_season(db, PlayerSeason, {
            "player_id":    player_id,
            "last_updated": now,
            **season,
        })


def get_all_player_ids(db: Session) -> list[int]:
    rows = db.query(PlayerSeason.player_id).distinct().all()
    return [r.player_id for r in rows]


# ---------------------------------------------------------------------------
# Pitchers
# ---------------------------------------------------------------------------

def get_pitcher(db: Session, player_id: int) -> Pitcher | None:
    return db.get(Pitcher, player_id)


def save_pitcher(db: Session, player_info: dict) -> None:
    """Insert or update a pitcher row, never overwriting existing non-null fields with null."""
    existing = db.get(Pitcher, player_info["player_id"])
    if existing is None:
        db.add(Pitcher(**player_info))
    else:
        for field, value in player_info.items():
            if field != "player_id" and value is not None:
                setattr(existing, field, value)


def search_pitchers_by_name(db: Session, name: str) -> list[Pitcher]:
    """Case-insensitive name search, best first (see search_bio_ranked)."""
    return [r for r, _ in search_bio_ranked(db, Pitcher, name)]


def get_pitcher_seasons(db: Session, player_id: int) -> list[PitcherSeason]:
    return db.query(PitcherSeason).filter(PitcherSeason.player_id == player_id).all()


def save_pitcher_seasons(db: Session, player_id: int, seasons: list[dict]) -> None:
    """Upsert pitching season rows. Same ON CONFLICT path as
    save_player_seasons — keeps pitcher_seasons free of duplicate
    (player_id, year) pairs even under parallel ingest. last_updated
    is stamped on every saved row (parallel to save_player_seasons)
    for the live-stats overlay comparison."""
    now = datetime.datetime.utcnow()
    for season in seasons:
        _upsert_season(db, PitcherSeason, {
            "player_id":    player_id,
            "last_updated": now,
            **season,
        })


def _upsert_stint(db: Session, model, row: dict) -> None:
    """Insert-or-update one per-team stint row keyed on the composite PK
    (player_id, year, team). Same PG-native ON CONFLICT path as
    _upsert_season, but with the three-column conflict target. `row` must
    contain player_id, year, and team; every other key becomes the SET."""
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        stmt = pg_insert(model).values(**row)
        update_cols = {
            k: stmt.excluded[k]
            for k in row.keys()
            if k not in ("player_id", "year", "team")
        }
        if update_cols:
            stmt = stmt.on_conflict_do_update(
                index_elements=["player_id", "year", "team"],
                set_=update_cols,
            )
        else:
            stmt = stmt.on_conflict_do_nothing(
                index_elements=["player_id", "year", "team"],
            )
        db.execute(stmt)
    else:
        db.merge(model(**row))


def save_player_season_stints(db: Session, stints: list[dict]) -> None:
    """Upsert per-team batting stint rows (one per player-year-team).
    Each dict carries its own player_id/year/team. last_updated stamped
    like the season saves."""
    now = datetime.datetime.utcnow()
    for stint in stints:
        _upsert_stint(db, PlayerSeasonStint, {"last_updated": now, **stint})


def save_pitcher_season_stints(db: Session, stints: list[dict]) -> None:
    """Upsert per-team pitching stint rows (one per player-year-team)."""
    now = datetime.datetime.utcnow()
    for stint in stints:
        _upsert_stint(db, PitcherSeasonStint, {"last_updated": now, **stint})


def _insert_stint_if_absent(db: Session, model, row: dict) -> bool:
    """Insert one stint row only when its (player_id, year, team) key is absent;
    an existing row is left exactly as it is. True when a row was inserted."""
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        stmt = pg_insert(model).values(**row).on_conflict_do_nothing(
            index_elements=["player_id", "year", "team"],
        )
        return (db.execute(stmt).rowcount or 0) == 1
    if db.get(model, (row["player_id"], row["year"], row["team"])) is not None:
        return False
    db.add(model(**row))
    db.flush()
    return True


def insert_absent_player_season_stints(db: Session, stints: list[dict]) -> int:
    """Insert-only counterpart of save_player_season_stints, for the Retrosheet
    ingest: a stint already stored is never rewritten. Returns rows inserted.

    ⚠️ The historical stints are corrected in place (batting G raised to every
    appearance, G_batted kept beside it). An upsert from a re-ingested CSV would
    silently put back whatever the CSV holds. The nightly's current-season stints
    still go through save_player_season_stints — they are meant to be rewritten."""
    now = datetime.datetime.utcnow()
    return sum(_insert_stint_if_absent(db, PlayerSeasonStint, {"last_updated": now, **s}) for s in stints)


def insert_absent_pitcher_season_stints(db: Session, stints: list[dict]) -> int:
    """Pitching twin of insert_absent_player_season_stints."""
    now = datetime.datetime.utcnow()
    return sum(_insert_stint_if_absent(db, PitcherSeasonStint, {"last_updated": now, **s}) for s in stints)


def get_all_pitcher_ids(db: Session) -> list[int]:
    rows = db.query(PitcherSeason.player_id).distinct().all()
    return [r.player_id for r in rows]


# ---------------------------------------------------------------------------
# Fielding
# ---------------------------------------------------------------------------

def get_player_fielding(db: Session, player_id: int) -> list[PlayerFielding]:
    return (
        db.query(PlayerFielding)
        .filter(PlayerFielding.player_id == player_id)
        .order_by(PlayerFielding.year, PlayerFielding.position)
        .all()
    )


def save_player_fielding(db: Session, player_id: int, rows: list[dict]) -> None:
    for r in rows:
        db.merge(PlayerFielding(player_id=player_id, **r))


# ---------------------------------------------------------------------------
# Awards & All-Star
# ---------------------------------------------------------------------------

def get_player_awards(db: Session, player_id: int) -> list[PlayerAward]:
    return (
        db.query(PlayerAward)
        .filter(PlayerAward.player_id == player_id)
        .order_by(PlayerAward.year, PlayerAward.award_name)
        .all()
    )


def save_player_awards(db: Session, rows: list[dict]) -> None:
    for r in rows:
        db.merge(PlayerAward(**r))


def get_player_allstar(db: Session, player_id: int) -> list[PlayerAllstar]:
    return (
        db.query(PlayerAllstar)
        .filter(PlayerAllstar.player_id == player_id)
        .order_by(PlayerAllstar.year, PlayerAllstar.game_num)
        .all()
    )


def save_player_allstar(db: Session, rows: list[dict]) -> None:
    for r in rows:
        db.merge(PlayerAllstar(**r))


def get_player_award_shares(db: Session, player_id: int) -> list[PlayerAwardShare]:
    return (
        db.query(PlayerAwardShare)
        .filter(PlayerAwardShare.player_id == player_id)
        .order_by(PlayerAwardShare.year,
                  PlayerAwardShare.award_id,
                  PlayerAwardShare.rank)
        .all()
    )


def get_award_share_voting(db: Session, award_id: str,
                           year: int, league: str) -> list[PlayerAwardShare]:
    """Ranked voting leaderboard for a specific (award, year, league)
    — caller turns each row into a `{player, points_won, …}` entry."""
    return (
        db.query(PlayerAwardShare)
        .filter(PlayerAwardShare.award_id == award_id,
                PlayerAwardShare.year == year,
                PlayerAwardShare.league == league)
        .order_by(PlayerAwardShare.rank)
        .all()
    )


def get_award_share_combos(db: Session, award_ids) -> list[tuple[str, int, str]]:
    """Distinct (award_id, year, league) triples that have voting data,
    restricted to `award_ids`. Lightweight metadata powering the
    `/awards/available` picker — caller groups these into per-award /
    per-year league sets."""
    rows = (
        db.query(PlayerAwardShare.award_id,
                 PlayerAwardShare.year,
                 PlayerAwardShare.league)
        .filter(PlayerAwardShare.award_id.in_(award_ids))
        .distinct()
        .all()
    )
    return [(r.award_id, r.year, r.league) for r in rows]


def save_player_award_shares(db: Session, rows: list[dict]) -> None:
    """Upsert award-share rows. PostgreSQL gets the native
    `INSERT ... ON CONFLICT (player_id, year, award_id, league)
    DO UPDATE SET ...` form so a re-run of the loader (or the
    `/admin/load-award-shares` endpoint) cleanly overwrites
    points / votes / rank in place instead of leaving stale rows
    or relying on db.merge's SELECT-then-UPDATE/INSERT round-trip.
    SQLite falls back to merge for local-dev compatibility."""
    if not rows:
        return
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        for r in rows:
            stmt = pg_insert(PlayerAwardShare).values(**r)
            update_cols = {
                k: stmt.excluded[k]
                for k in r.keys()
                if k not in ("player_id", "year", "award_id", "league")
            }
            if update_cols:
                stmt = stmt.on_conflict_do_update(
                    index_elements=["player_id", "year", "award_id", "league"],
                    set_=update_cols,
                )
            else:
                stmt = stmt.on_conflict_do_nothing(
                    index_elements=["player_id", "year", "award_id", "league"],
                )
            db.execute(stmt)
    else:
        for r in rows:
            db.merge(PlayerAwardShare(**r))


# ---------------------------------------------------------------------------
# Postseason
# ---------------------------------------------------------------------------

def save_player_postseason_batting(db: Session, rows: list[dict]) -> None:
    for r in rows:
        db.merge(PlayerPostseasonBatting(**r))


def save_player_postseason_pitching(db: Session, rows: list[dict]) -> None:
    for r in rows:
        db.merge(PlayerPostseasonPitching(**r))


# ---------------------------------------------------------------------------
# Hall of Fame
# ---------------------------------------------------------------------------

def get_player_hof(db: Session, player_id: int) -> list[PlayerHof]:
    return (
        db.query(PlayerHof)
        .filter(PlayerHof.player_id == player_id)
        .order_by(PlayerHof.year_inducted, PlayerHof.voted_by)
        .all()
    )


def save_player_hof(db: Session, rows: list[dict]) -> None:
    for r in rows:
        db.merge(PlayerHof(**r))


# ---------------------------------------------------------------------------
# Game logs (batting + pitching)
# ---------------------------------------------------------------------------

def get_batting_gamelogs(
    db: Session,
    player_id: int,
    season: int | None = None,
    last_n: int | None = None,
    batted_only: bool = False,
) -> list[BattingGameLog]:
    """`batted_only` keeps games with a plate appearance — PA, AB or BB
    above zero, nulls as zero, the same test the BDL parser applies. The
    filter runs BEFORE `last_n`, so a last-15 window is fifteen games the
    player batted in, not fifteen games minus his pinch-running ones. The
    game log itself (Recent Games) leaves it off and shows every game."""
    q = (
        db.query(BattingGameLog)
        .filter(BattingGameLog.player_id == player_id)
        .order_by(BattingGameLog.game_date.desc(), BattingGameLog.game_start.desc().nulls_last(),
                  BattingGameLog.game_id.desc())
    )
    if season is not None:
        q = q.filter(BattingGameLog.season == season)
    if batted_only:
        q = q.filter(or_(func.coalesce(BattingGameLog.PA, 0) > 0,
                         func.coalesce(BattingGameLog.AB, 0) > 0,
                         func.coalesce(BattingGameLog.BB, 0) > 0))
    if last_n is not None:
        q = q.limit(last_n)
    return q.all()


def _keep_known(db: Session, model, row: dict) -> dict:
    """⚠️ NEVER REPLACE A KNOWN VALUE WITH NULL (Isaac, 2026-10-18). balldontlie
    can re-ship a game's line without the detail it had before (Connor Joe
    06-19: PA 2 -> null), and the nightly re-reads recent dates, the catch-up
    re-reads doubleheader dates and the backfills re-read any range. A NULL
    arriving for a column the stored row already has keeps the stored value; a
    real value still replaces it (a scoring correction)."""
    existing = db.get(model, (row["player_id"], row["game_id"]))
    if existing is None:
        return row
    return {k: (getattr(existing, k) if v is None and getattr(existing, k, None) is not None else v)
            for k, v in row.items()}


def save_batting_gamelogs(db: Session, player_id: int, games: list[dict]) -> None:
    for g in games:
        # Allow callers to pass dicts that already contain player_id; trust the
        # arg over the dict to keep things consistent.
        merged = _keep_known(db, BattingGameLog, {**g, "player_id": player_id})
        db.merge(BattingGameLog(**merged))


def get_pitching_gamelogs(
    db: Session,
    player_id: int,
    season: int | None = None,
    last_n: int | None = None,
    faced_batter_only: bool = False,
) -> list[PitchingGameLog]:
    """`faced_batter_only` keeps games where the pitcher faced a batter,
    applied before `last_n` like `batted_only` above.

    ⚠️ A PROXY: the table has no batters-faced column, so "faced a batter"
    is read as IP > 0 or any of H / BB / HBP / SO / R above zero. It misses
    only a zero-out appearance whose every batter reached on an error. Of
    the 2026 rows, the three it rejects are all legacy MLB-path rows from
    before 05-19. Storing BDL's `batters_faced` would make it exact."""
    q = (
        db.query(PitchingGameLog)
        .filter(PitchingGameLog.player_id == player_id)
        .order_by(PitchingGameLog.game_date.desc(), PitchingGameLog.game_start.desc().nulls_last(),
                  PitchingGameLog.game_id.desc())
    )
    if season is not None:
        q = q.filter(PitchingGameLog.season == season)
    if faced_batter_only:
        q = q.filter(or_(func.coalesce(PitchingGameLog.IP, 0) > 0,
                         *(func.coalesce(c, 0) > 0 for c in (
                             PitchingGameLog.H, PitchingGameLog.BB,
                             PitchingGameLog.HBP, PitchingGameLog.SO,
                             PitchingGameLog.R))))
    if last_n is not None:
        q = q.limit(last_n)
    return q.all()


def save_pitching_gamelogs(db: Session, player_id: int, games: list[dict]) -> None:
    for g in games:
        merged = _keep_known(db, PitchingGameLog, {**g, "player_id": player_id})
        db.merge(PitchingGameLog(**merged))


def bulk_insert_gamelogs(db: Session, model, rows: list[dict]) -> int:
    """Fast batched INSERT ... ON CONFLICT (player_id, game_id) DO NOTHING for
    gamelog rows (each dict carries its own player_id + game_id). Used by the
    Retrosheet historical backfill, which writes millions of rows and can't
    afford the per-row SELECT of db.merge(). Existing rows (e.g. a re-run, or
    the 2000+ BDL/MLB rows) are left untouched — DO NOTHING, never overwrite.
    SQLite falls back to per-row merge. Returns the number of rows submitted."""
    if not rows:
        return 0
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        db.execute(
            pg_insert(model).values(rows).on_conflict_do_nothing(
                index_elements=["player_id", "game_id"],
            )
        )
    else:
        for r in rows:
            db.merge(model(**r))
    return len(rows)


def bulk_insert_postseason(db: Session, model, rows: list[dict]) -> int:
    """INSERT ... ON CONFLICT DO NOTHING for the postseason game-log tables.

    Their identity is nullable (see `PostseasonBattingGameLog`), so each row
    conflicts on the partial unique index of its SOURCE id, which it always
    carries and which holds whether or not it is mapped: a Retrosheet row on
    (game_id, retro_player_id), a balldontlie row on (game_id, bdl_player_id).
    A row with neither falls back to (game_id, player_id). An existing row is
    never rewritten.

    ⚠️ A row with NO player id at all raises: no row is ever silently
    dropped. Returns rows submitted."""
    if not rows:
        return 0
    groups = ([], [], [])
    for r in rows:
        if r.get("retro_player_id"):
            groups[0].append(r)
        elif r.get("bdl_player_id") is not None:
            groups[1].append(r)
        elif r.get("player_id") is not None:
            groups[2].append(r)
        else:
            raise ValueError(f"postseason row with no player id: game {r.get('game_id')}")
    for group, cols, where in (
        (groups[0], ["game_id", "retro_player_id"], "retro_player_id IS NOT NULL"),
        (groups[1], ["game_id", "bdl_player_id"], "bdl_player_id IS NOT NULL"),
        (groups[2], ["game_id", "player_id"], "player_id IS NOT NULL"),
    ):
        if group:
            db.execute(pg_insert(model).values(group).on_conflict_do_nothing(
                index_elements=cols, index_where=_sa_text(where)))
    return sum(len(g) for g in groups)


# Columns the lineup re-ingest is allowed to touch. Deliberately NOT the stat
# columns: those already carry the `/admin/repair-attributed` corrections and
# the 2000+ BDL/MLB values, and a re-run of a source that disagrees with a
# scorer's later revision would silently undo the repair.
#
# ⚠️ PER TARGET, NOT ONE SHARED CONSTANT. batting_gamelogs has `pos` and
# pitching_gamelogs does not, so a single list naming all three would compile a
# statement referencing a column that is not there and fail every batch of the
# pitching run.
_LINEUP_COLS = ("slot", "seq", "pos")
_PITCHING_LINEUP_COLS = ("slot", "seq")


def bulk_upsert_gamelog_lineup(db: Session, model, rows: list[dict],
                               columns: tuple = _LINEUP_COLS) -> int:
    """Batched INSERT ... ON CONFLICT (player_id, game_id) DO UPDATE, updating
    ONLY slot / seq / pos.

    `bulk_insert_gamelogs` above is DO NOTHING, which is right for a backfill
    and useless for a re-ingest: every historical row already exists, so a
    re-run through it writes exactly zero. This is the narrow counterpart —
    new rows insert whole, existing rows have three columns filled in and
    everything else left exactly as it stands.

    ONE ROW PER (player_id, game_id), enforced here rather than assumed.
    Postgres refuses an ON CONFLICT DO UPDATE that would touch the same row
    twice in one statement, and the caller's dedupe key is
    (person, game, slot, seq) — so a man who occupied two lineup slots in one
    game arrives as two rows.

    Per year that is one to five pairs out of ~25,000 rows, and it took out SIX
    of the first eighteen years measured: 1899, 1908, 1909, 1911, 1913, 1915.
    The failure hides in the worst way — the offending BATCH aborts, so the year
    lands at a round multiple of the batch size (6,000 of 17,267 in 1899), the
    exception is swallowed per-year, and the run reports success and moves on.
    Only a per-year count of rows actually carrying a slot makes it visible.
    `bulk_insert_gamelogs` never had to care: DO NOTHING tolerates the repeat.

    The kept row is his FIRST appearance — lowest `seq`, then lowest `slot` —
    because that is the slot he entered the game in, which is what a box score
    records. Billy Hill starting at 9 and moving to 1 is recorded at 9."""
    if not rows:
        return 0
    seen: dict = {}
    for r in rows:
        k = (r["player_id"], r["game_id"])
        prior = seen.get(k)
        if prior is None or (r.get("seq") or 0, r.get("slot") or 0) < \
                            (prior.get("seq") or 0, prior.get("slot") or 0):
            seen[k] = r
    rows = list(seen.values())
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        stmt = pg_insert(model).values(rows)
        db.execute(stmt.on_conflict_do_update(
            index_elements=["player_id", "game_id"],
            set_={c: getattr(stmt.excluded, c) for c in columns},
        ))
    else:
        for r in rows:
            existing = db.get(model, (r["player_id"], r["game_id"]))
            if existing is None:
                db.merge(model(**r))
            else:
                for c in columns:
                    setattr(existing, c, r.get(c))
    return len(rows)


def bulk_update_pitch_counts(db: Session, rows: list[dict]) -> tuple[int, int, int]:
    """Set `pitching_gamelogs.pitches` on rows that ALREADY EXIST. Returns
    (offered, matched, changed).

    The one column it writes is named in the statement rather than passed as a
    `columns` tuple. `_LINEUP_COLS` / `_PITCHING_LINEUP_COLS` mean "what the
    lineup re-ingest may write"; making this share one of them, or take its own
    parameter, would let a caller point a pitch-count pass at a stat column.

    ⚠️ THIS NEVER INSERTS, AND THAT IS THE WHOLE DIFFERENCE FROM
    `bulk_upsert_gamelog_lineup`. That one is INSERT ... ON CONFLICT DO UPDATE,
    which is right for a column being FILLED IN across rows the same ingest
    created. This pass recomputes an EXISTING column from a different source —
    Retrosheet's event files rather than the Chadwick daybyday — and the two
    sources do not agree on which appearances exist. An event file carries
    pitchers the daybyday appearance gate dropped, so an upsert here would
    manufacture a `pitching_gamelogs` row holding a pitch count and NULL for
    innings, decision, opponent and every other column: a phantom appearance
    that no box score can render and no aggregate can be trusted over. A plain
    UPDATE simply matches nothing, and the caller reports the gap.

    THE OPPOSITE GAP IS ALSO LEFT ALONE. Rows we hold that the event files have
    no pitch data for — a game whose `info,pitches` says `none`, every season
    before 1988 — are never offered by the caller, so they keep whatever they
    carry. `pitches` is nullable and an unrecorded count must stay NULL rather
    than becoming a very confident 0.

    `matched` and `changed` are counted separately on purpose. A batch that
    matches everything and changes nothing is a healthy season; a batch that
    matches nothing at all is a broken join, and the two are indistinguishable
    from a single write count.

    ONE ROW PER (player_id, game_id), enforced rather than assumed — the same
    rule `bulk_upsert_gamelog_lineup` learned the hard way, for a different
    reason. There the repeat aborted the batch; here an `UPDATE ... FROM` with
    a duplicate key applies both values in an unspecified order and reports
    success, which is worse. The caller dedupes and counts collisions so they
    are reported rather than resolved silently."""
    if not rows:
        return 0, 0, 0
    offered = len(rows)
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        params = {
            "pids": [r["player_id"] for r in rows],
            "gids": [r["game_id"] for r in rows],
            "pcs":  [r["pitches"] for r in rows],
        }
        src = ("SELECT unnest(CAST(:pids AS integer[])) AS player_id, "
               "       unnest(CAST(:gids AS text[]))    AS game_id, "
               "       unnest(CAST(:pcs  AS integer[])) AS pitches")
        matched, changed = db.execute(_sa_text(
            f"WITH v AS ({src}) "
            "SELECT count(*), "
            "       count(*) FILTER (WHERE g.pitches IS DISTINCT FROM v.pitches) "
            "FROM v JOIN pitching_gamelogs g "
            "  ON g.player_id = v.player_id AND g.game_id = v.game_id"
        ), params).one()
        db.execute(_sa_text(
            f"WITH v AS ({src}) "
            "UPDATE pitching_gamelogs g SET pitches = v.pitches "
            "FROM v "
            "WHERE g.player_id = v.player_id AND g.game_id = v.game_id "
            "  AND g.pitches IS DISTINCT FROM v.pitches"
        ), params)
        return offered, int(matched), int(changed)
    matched = changed = 0
    for r in rows:
        existing = db.get(PitchingGameLog, (r["player_id"], r["game_id"]))
        if existing is None:
            continue
        matched += 1
        if existing.pitches != r["pitches"]:
            existing.pitches = r["pitches"]
            changed += 1
    return offered, matched, changed


# ---------------------------------------------------------------------------
# Team standings
# ---------------------------------------------------------------------------

def get_team_standings(db: Session, year: int) -> list[TeamSeason]:
    return (
        db.query(TeamSeason)
        .filter(TeamSeason.year == year)
        .order_by(TeamSeason.league, TeamSeason.division, TeamSeason.rank)
        .all()
    )


def get_team_history_by_franchise(db: Session, franch_id: str) -> list[TeamSeason]:
    return (
        db.query(TeamSeason)
        .filter(TeamSeason.franch_id == franch_id)
        .order_by(TeamSeason.year)
        .all()
    )


def get_team_franchise(db: Session, team_id: str) -> str | None:
    """Resolve a teamID (or franchID) to its franchID. Looks at the latest
    matching row to handle teams that changed teamID across history."""
    row = (
        db.query(TeamSeason.franch_id)
        .filter((TeamSeason.team_id == team_id) | (TeamSeason.franch_id == team_id))
        .order_by(TeamSeason.year.desc())
        .first()
    )
    return row.franch_id if row else None


def save_team_seasons(db: Session, rows: list[dict], fill_only: bool = False) -> None:
    """Upsert team-season rows. Stamps last_updated=utcnow() on every row so
    the standings endpoint can show "data as of X".

    `fill_only` (the yearly Lahman load): on a row we already hold, only its blank columns are
    written and its stamp is left alone, so corrected standings stay corrected."""
    now = datetime.datetime.utcnow()
    for r in rows:
        if fill_only:
            row = db.get(TeamSeason, (r["year"], r["team_id"]))
            if row is not None:
                for k, v in r.items():
                    if v is not None and getattr(row, k) is None:
                        setattr(row, k, v)
                continue
        db.merge(TeamSeason(last_updated=now, **r))


# ---------------------------------------------------------------------------
# Series post (postseason series outcomes — Lahman SeriesPost.csv)
# ---------------------------------------------------------------------------

def series_post_years(db: Session) -> set[int]:
    """The years that have postseason series rows."""
    return {y for (y,) in db.query(SeriesPost.year).distinct()}


def save_series_post(db: Session, rows: list[dict]) -> None:
    """Upsert series-post rows by (year, round, team_id_winner).
    PostgreSQL takes the native `ON CONFLICT ... DO UPDATE` form
    keyed off the `uq_series_post` unique constraint so a re-run of
    the loader (or `/admin/load-series-post`) cleanly overwrites
    wins/losses/ties in place. SQLite falls back to a select-then-
    update-or-insert pattern because `db.merge` needs a primary-key
    match — the autoincrement `id` PK isn't known at the application
    side until the row is already saved, so merge can't help here.
    """
    if not rows:
        return
    dialect = db.bind.dialect.name if db.bind is not None else ""
    if dialect == "postgresql":
        for r in rows:
            stmt = pg_insert(SeriesPost).values(**r)
            update_cols = {
                k: stmt.excluded[k]
                for k in r.keys()
                if k not in ("year", "round", "team_id_winner")
            }
            if update_cols:
                stmt = stmt.on_conflict_do_update(
                    constraint="uq_series_post",
                    set_=update_cols,
                )
            else:
                stmt = stmt.on_conflict_do_nothing(constraint="uq_series_post")
            db.execute(stmt)
    else:
        for r in rows:
            existing = (
                db.query(SeriesPost)
                  .filter(SeriesPost.year           == r["year"],
                          SeriesPost.round          == r["round"],
                          SeriesPost.team_id_winner == r["team_id_winner"])
                  .first()
            )
            if existing is None:
                db.add(SeriesPost(**r))
            else:
                for k, v in r.items():
                    if k not in ("year", "round", "team_id_winner"):
                        setattr(existing, k, v)


def get_series_post_by_team(
    db: Session, franch_id: str, year_from: int | None = None,
) -> list[SeriesPost]:
    """Return all postseason series involving any team that's
    historically been part of `franch_id`'s franchise — either as
    winner or loser. Resolves the team_id list off `team_seasons`
    so a relocation/rename (e.g. MON → WSN) surfaces both sides of
    the franchise's history in one call. Sorted by year desc, then
    round."""
    team_ids = [
        r.team_id for r in
        db.query(TeamSeason.team_id)
          .filter(TeamSeason.franch_id == franch_id)
          .distinct()
          .all()
    ]
    if not team_ids:
        return []
    q = (
        db.query(SeriesPost)
          .filter(or_(
              SeriesPost.team_id_winner.in_(team_ids),
              SeriesPost.team_id_loser.in_(team_ids),
          ))
    )
    if year_from is not None:
        q = q.filter(SeriesPost.year >= year_from)
    return q.order_by(SeriesPost.year.desc(), SeriesPost.round).all()


def get_series_post_years(db: Session) -> list[int]:
    """Distinct years that have postseason series, newest first. Drives the
    Playoff History year picker — years with no postseason (1904, 1994, …) are
    simply absent."""
    rows = (
        db.query(SeriesPost.year)
          .distinct()
          .order_by(SeriesPost.year.desc())
          .all()
    )
    return [r.year for r in rows]


def get_series_post_by_year(db: Session, year: int) -> list[SeriesPost]:
    """All postseason series for one year, both leagues. Ordered by round so a
    multi-round year reads in a stable order; the caller maps each raw round
    code to a bracket slot."""
    return (
        db.query(SeriesPost)
          .filter(SeriesPost.year == year)
          .order_by(SeriesPost.round)
          .all()
    )


def get_world_series_results(db: Session) -> list[SeriesPost]:
    """Every World Series result (round == 'WS'), newest year first. Powers the
    Playoff History champions list. Pre-1969 the WS row is simply the year's
    champion; older WS-equivalent rows that carry the 'WS' code are included."""
    return (
        db.query(SeriesPost)
          .filter(SeriesPost.round == "WS")
          .order_by(SeriesPost.year.desc())
          .all()
    )
