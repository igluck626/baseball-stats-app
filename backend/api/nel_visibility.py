"""Hide the Negro Leagues from what users see (Isaac 2026-11-27: option A, "hide them with a server switch").

Our Negro Leagues records are incomplete (Josh Gibson, Oscar Charleston, Cool Papa Bell, Turkey Stearnes and Bullet Rogan
aren't in them at all), so with HIDE_NEGRO_LEAGUES on, users see none of it:
  • a player who only played in the Negro Leagues is gone (search, his pages, leaderboards, rosters, Ask);
  • a player who also played in the majors (Mays, Robinson, Paige, ...) keeps only those seasons;
  • Negro Leagues team-seasons, East-West All-Star selections and postseason lines are gone.
Nothing is deleted. The switch off (unset) is today's app, exactly.

⚠️ HOW: NOT query by query. The 12 tables that hold Negro Leagues rows (found by scanning every table, 2026-11-27) each
get a filtered view of the same name in the `visible` schema, and a user request's transactions run with
`search_path = visible, public`, so every query that names one of those tables, today's and future ones, reads the
filtered view. Only user requests: GET/HEAD routes and POST /ask, never /admin. Background jobs (the nightly, the WAR
step, warm-ups) have no request and keep reading the full tables, so nothing they compute or write changes.

The views are `SELECT *` views, which Postgres expands to the table's columns when the view is made: a column added to a
table later (init_db adds them) would be missing from its view. ensure_views() remakes any view whose columns differ
from its table's, or whose filter changed (a fingerprint of its definition is its comment), at startup and after a
migration; until it has succeeded the filter stays off (the app shows
everything, never errors), and GET / says which.
"""
import contextvars
import hashlib
import logging
import os

from sqlalchemy import event, text

from postseason_stats import NEGRO_CIRCUITS

log = logging.getLogger("baseball_api")

SCHEMA = "visible"
_LOCK = 0x4E454C56                       # 'NELV': one ensure_views at a time across workers
_L = "(" + ", ".join(f"'{lg}'" for lg in sorted(NEGRO_CIRCUITS)) + ")"
# player_allstar's Negro Leagues games: East-West (EAS/WES, also circuits above) and North-South (SAS/NOS 1937-45,
# NNN/NNS 1943). Every All-Star row that isn't AL or NL is one of these (checked 2026-11-27).
_ALLSTAR = "(" + ", ".join(f"'{lg}'" for lg in sorted(set(NEGRO_CIRCUITS) | {"SAS", "NOS", "NNN", "NNS"})) + ")"


def _hidden_player(alias: str) -> str:
    """True for a player whose every season row (batting or pitching) is in a Negro Leagues circuit."""
    return (f"(EXISTS (SELECT 1 FROM public.player_seasons s WHERE s.player_id = {alias}.player_id AND s.league IN {_L})"
            f" OR EXISTS (SELECT 1 FROM public.pitcher_seasons s WHERE s.player_id = {alias}.player_id AND s.league IN {_L}))"
            f" AND NOT EXISTS (SELECT 1 FROM public.player_seasons s WHERE s.player_id = {alias}.player_id"
            f" AND coalesce(s.league, '') NOT IN {_L})"
            f" AND NOT EXISTS (SELECT 1 FROM public.pitcher_seasons s WHERE s.player_id = {alias}.player_id"
            f" AND coalesce(s.league, '') NOT IN {_L})")


def _league_ok(alias: str) -> str:
    return f"coalesce({alias}.league, '') NOT IN {_L}"


def _team_season_ok(alias: str) -> str:
    """Not on a Negro Leagues team-season. By (team, year): three ids (HAR, SL2, SL3) are 1870s major-league clubs too."""
    return (f"NOT EXISTS (SELECT 1 FROM public.team_seasons t WHERE t.team_id = {alias}.team AND t.year = {alias}.year"
            f" AND t.league IN {_L})")


# table → the rows users may see
VIEWS = {
    "players":                    f"NOT ({_hidden_player('x')})",
    "pitchers":                   f"NOT ({_hidden_player('x')})",
    "player_hof":                 f"NOT ({_hidden_player('x')})",
    "player_seasons":             _league_ok("x"),
    "pitcher_seasons":            _league_ok("x"),
    "team_seasons":               _league_ok("x"),
    "player_allstar":             f"coalesce(x.league, '') NOT IN {_ALLSTAR} AND NOT ({_hidden_player('x')})",
    "player_postseason_batting":  _league_ok("x"),
    "player_postseason_pitching": _league_ok("x"),
    "player_fielding":            _team_season_ok("x"),
    "player_season_teams":        _team_season_ok("x"),
    "pitcher_season_teams":       _team_season_ok("x"),
}

_request = contextvars.ContextVar("nel_hidden_request", default=False)
_state = {"switch": False, "filtering": False, "views": "not checked", "error": None}


def switch_on() -> bool:
    return os.getenv("HIDE_NEGRO_LEAGUES", "").strip().lower() in ("1", "true", "on", "yes")


def view_sql(table: str) -> str:
    return f"CREATE VIEW {SCHEMA}.{table} AS SELECT * FROM public.{table} x WHERE {VIEWS[table]}"


def _tag(table: str) -> str:
    """Stamped on each view as its comment: a changed filter (this file) remakes the view, not only a changed column."""
    return "nel_visibility " + hashlib.sha256(view_sql(table).encode()).hexdigest()[:16]


def _comment(conn, table: str):
    return conn.execute(text("SELECT obj_description(to_regclass(:v), 'pg_class')"), {"v": f"{SCHEMA}.{table}"}).scalar()


def _columns(conn, schema: str, table: str) -> list:
    return [r[0] for r in conn.execute(text(
        "SELECT column_name FROM information_schema.columns WHERE table_schema = :s AND table_name = :t "
        "ORDER BY ordinal_position"), {"s": schema, "t": table})]


def ensure_views(engine) -> dict:
    """With the switch on: make or remake the views so each has exactly its table's columns, then turn filtering on.
    Off: filtering off, nothing touched. Any failure leaves filtering off and is logged (never an error to users)."""
    _state.update(switch=switch_on(), filtering=False, error=None, stray=[])
    if not _state["switch"]:
        _state["views"] = "not used (switch off)"
        return dict(_state)
    if engine is None:
        _state.update(views="no database", error="no database")
        return dict(_state)
    try:
        remade = []
        with engine.begin() as conn:
            conn.execute(text("SELECT pg_advisory_xact_lock(:k)"), {"k": _LOCK})
            conn.execute(text(f"CREATE SCHEMA IF NOT EXISTS {SCHEMA}"))
            for table in VIEWS:
                want = _columns(conn, "public", table)
                if not want:
                    raise RuntimeError(f"table {table} not found")
                if _columns(conn, SCHEMA, table) != want or _comment(conn, table) != _tag(table):
                    conn.execute(text(f"DROP VIEW IF EXISTS {SCHEMA}.{table}"))
                    conn.execute(text(view_sql(table)))
                    conn.execute(text(f"COMMENT ON VIEW {SCHEMA}.{table} IS '{_tag(table)}'"))
                    remade.append(table)
                if _columns(conn, SCHEMA, table) != want:
                    raise RuntimeError(f"view {table} doesn't match its table after remaking it")
            # Anything in the schema that is NOT one of our views was made there by mistake: a user request runs
            # with search_path = visible, public, so a bare CREATE TABLE IF NOT EXISTS lands HERE and every read of
            # that name then hits the empty copy (news_articles, 2026-11-28: Home's news vanished for three days).
            # Reported, never dropped: removing a table is a database write that needs a person.
            stray = [r[0] for r in conn.execute(text(
                "SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                "WHERE n.nspname = :s AND c.relkind IN ('r', 'p', 'm', 'f') ORDER BY 1"), {"s": SCHEMA})]
        _state.update(filtering=True, stray=stray,
                      views=f"{len(VIEWS)} ok" + (f", remade {remade}" if remade else "")
                      + (f", STRAY TABLES {stray}" if stray else ""))
        log.info("[negro-leagues] hidden from user requests (views: %s)", _state["views"])
        if stray:
            log.error("[negro-leagues] tables in schema %s that shadow the real ones for user requests: %s — a bare "
                      "CREATE made them; name the table public.<name> in that code, then drop them", SCHEMA, stray)
    except Exception as e:  # noqa: BLE001
        _state.update(filtering=False, views="failed", error=f"{type(e).__name__}: {e}")
        log.error("[negro-leagues] HIDE_NEGRO_LEAGUES is on but the views failed, so nothing is hidden: %s", _state["error"])
    return dict(_state)


def applies(method: str, path: str) -> bool:
    """User requests only: GET/HEAD routes and POST /ask, never the admin routes."""
    if path == "/admin" or path.startswith("/admin/"):
        return False
    return method in ("GET", "HEAD") or path == "/ask"


def enter(method: str, path: str):
    return _request.set(applies(method, path))


def leave(token) -> None:
    _request.reset(token)


def install(engine) -> None:
    """Every transaction of a user request reads the views (SET LOCAL: it ends with the transaction, so a pooled
    connection never carries it into the next one)."""
    if engine is None or getattr(engine, "_nel_installed", False):
        return

    @event.listens_for(engine, "begin")
    def _begin(conn):
        if _state["filtering"] and _request.get():
            conn.exec_driver_sql(f"SET LOCAL search_path TO {SCHEMA}, public")

    engine._nel_installed = True


def status() -> dict:
    return {"switch": _state["switch"], "filtering": _state["filtering"], "views": _state["views"],
            **({"error": _state["error"].split(":")[0]} if _state["error"] else {}),
            **({"stray_tables": list(_state["stray"])} if _state.get("stray") else {})}
