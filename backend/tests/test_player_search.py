#!/usr/bin/env python3
"""Player search (GET /players/search → data_service.search_player → crud.search_bio_ranked).

⚠️ THE CHECKS THAT MATTER:
  • a query of one-letter words ("A J", "a ") matches nobody — it used to match EVERY player (each costing several
    queries: a timeout and a cheap way to load the server)
  • results are ranked, best first: a full-name exact match, then names with a word starting with the query, then
    career WAR plus a boost for a player active this season (Isaac, 2026-12-01); the old search returned every match
    in no order ("jo": 1,877 players, 18 s)
  • at most SEARCH_LIMIT players, batters and pitchers merged in one order
  • a one-word query isn't an "exact" match for a one-name record ("Smith"); name suffixes are ignored
  • LIKE wildcards in the query are literal; a database error is a 503, not "No players found"

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest. Run: <backend python> backend/tests/test_player_search.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ.pop("DATABASE_URL", None)
os.environ["WAR_VERSION"] = "v2"
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
srv = pgserver.get_server(tempfile.mkdtemp(prefix="player_search_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from sqlalchemy import text  # noqa: E402
from database import connection, crud  # noqa: E402
from database.models import Base, Player, Pitcher, PlayerSeason, PitcherSeason, WarSeason  # noqa: E402
import data_service as ds  # noqa: E402

eng = connection._engine
Base.metadata.create_all(eng, tables=[t.__table__ for t in (Player, Pitcher, PlayerSeason, PitcherSeason, WarSeason)]
                         + [Base.metadata.tables[n] for n in ('player_hof', 'player_season_stints', 'pitcher_season_stints')])
BATTERS = [(1, "Joe Oldtimer", 1890), (2, "Connor Joe", 2026), (3, "Bojo Middle", 2026), (4, "Ken Griffey", 1999),
           (30, "Ronald Acuña", 2026), (31, "J. D. Martinez", 2024), (32, "Jose Ramirez", 2020), (33, "Tyler O'Neill", 2026),
           (34, "Hyun Jin Ryu", 2023), (35, "CC Sabathia", 2019), (36, "Pete Crow-Armstrong", 2026),
           (5, "Smith", 1921), (6, "Will Smith", 2026), (7, "Joe 100%_Sign", 2000)]
PITCHERS = [(20, "Jose Pitcher", 2025), (6, "Will Smith", 2026)]
with eng.begin() as c:
    for pid, name, yr in BATTERS:
        c.execute(text("INSERT INTO players (player_id, name) VALUES (:p, :n)"), {"p": pid, "n": name})
        c.execute(text("INSERT INTO player_seasons (player_id, year, team, \"G\") VALUES (:p, :y, 'NYA', 10)"), {"p": pid, "y": yr})
    for pid, name, yr in PITCHERS:
        c.execute(text("INSERT INTO pitchers (player_id, name) VALUES (:p, :n)"), {"p": pid, "n": name})
        c.execute(text("INSERT INTO pitcher_seasons (player_id, year, team, \"G\") VALUES (:p, :y, 'NYA', 10)"), {"p": pid, "y": yr})
    for i in range(100, 180):                       # 80 more "Joe"s, no WAR, no seasons, on a roster
        c.execute(text("INSERT INTO players (player_id, name, bdl_id) VALUES (:p, :n, :p)"), {"p": i, "n": f"Joe Filler{i}"})
    c.execute(text("INSERT INTO players (player_id, name) VALUES (200, 'Emptina Page')"))        # no season, no roster id
    c.execute(text("INSERT INTO pitchers (player_id, name) VALUES (200, 'Emptina Page')"))
    c.execute(text("INSERT INTO players (player_id, name, bdl_id) VALUES (201, 'Emptina Rookie', 99201)"))
    c.execute(text("INSERT INTO players (player_id, name) VALUES (202, 'Emptina Hurler')"))
    c.execute(text("INSERT INTO pitcher_seasons (player_id, year, team, \"G\") VALUES (202, 1950, 'NYA', 3)"))
    # career WAR (v2): the retired star, a decent current player, a current role player; plus a different version
    for pid, war, role in ((1, 80.0, "hit"), (2, 10.0, "hit"), (20, 3.0, "pit"), (7, 40.0, "hit"), (3, 120.0, "hit"),
                           (6, 5.0, "hit"), (6, 6.0, "pit"), (5, 30.0, "hit")):
        c.execute(text("INSERT INTO war_seasons (player_id, year, role, method_version, war, data_tier, params_sha, run_id, computed_at) "
                       "VALUES (:p, 2000, :r, 'v2', :w, 'final', 'x', 'test', now())"),
                  {"p": pid, "r": role, "w": war})
    c.execute(text("INSERT INTO war_seasons (player_id, year, role, method_version, war, data_tier, params_sha, run_id, computed_at) "
                   "VALUES (2, 2001, 'hit', 'v1', 500, 'final', 'x', 'test', now())"))


def names(q):
    return [r["name"] for r in ds.search_player(q)]


print("no match-everything")
for q in ("A J", "a ", "  ", "j r"):
    check(f"{q!r} matches nobody", names(q) == [], names(q)[:3])

print("ranked, best first")
jo = names("jo")
check("word-start matches by career WAR + 25 if active: Oldtimer 80, Joe 100%_Sign 40, Connor Joe 10+25, Jose Pitcher 3",
      jo[:4] == ["Joe Oldtimer", "Joe 100%_Sign", "Connor Joe", "Jose Pitcher"], jo[:5])
check("...a mid-word match (Bojo, 120 WAR) still comes after every word-start match", "Bojo Middle" not in jo[:50] or
      jo.index("Bojo Middle") > jo.index("Jose Pitcher"), jo)
check("only the served WAR version counts (Connor Joe's 500 'v1' WAR is ignored)", jo[0] == "Joe Oldtimer", jo[:3])
check(f"at most {crud.SEARCH_LIMIT} players", len(jo) == crud.SEARCH_LIMIT, len(jo))
check("batters and pitchers in one list, a two-way record once", names("will smith") == ["Will Smith"], names("will smith"))
sm = names("smith")
check("a one-word query isn't an exact match for a one-name record, and a two-way player's WAR is both roles: "
      "Will Smith (5+6+25 = 36) before 'Smith' (30)", sm.index("Will Smith") < sm.index("Smith"), sm)
check("name suffixes are ignored: 'Ken Griffey Jr' finds Ken Griffey", names("Ken Griffey Jr") == ["Ken Griffey"])
check("LIKE wildcards are literal: '100%_' finds only the name that has them", names("100%_") == ["Joe 100%_Sign"], names("100%_"))

print("empty pages")
check("a man with no season and no roster id isn't offered; a new roster man and a pitcher in the batters' table are",
      sorted(names("emptina")) == ["Emptina Hurler", "Emptina Rookie"], names("emptina"))

print("accents, initials, apostrophes, hyphens")
for q, want in (("Ronald Acuna", "Ronald Acuña"), ("Acuña", "Ronald Acuña"), ("acun\u0303a", "Ronald Acuña"),
                ("J.D. Martinez", "J. D. Martinez"), ("JD Martinez", "J. D. Martinez"), ("J D Martinez", "J. D. Martinez"),
                ("J. D. Martinez", "J. D. Martinez"), ("José Ramírez", "Jose Ramirez"), ("Jose Ramirez", "Jose Ramirez"),
                ("Tyler O\u2019Neill", "Tyler O'Neill"), ("oneill", "Tyler O'Neill"), ("O'Neill", "Tyler O'Neill"),
                ("Hyun-Jin Ryu", "Hyun Jin Ryu"), ("C.C. Sabathia", "CC Sabathia"),
                ("Crow Armstrong", "Pete Crow-Armstrong"), ("Crow-Armstrong", "Pete Crow-Armstrong")):
    check(f"{q!r} finds {want}", names(q) == [want], names(q)[:4])
with eng.connect() as c:
    odd = "ÁÉÍÓÚÑÜŞČŁØ É. Ö-ü O\u2019x J. T. y"
    from sqlalchemy import select, literal
    got = c.execute(select(crud._normalized(literal(odd)))).scalar()
check("the database folds a name exactly as Python folds the query", " ".join(got.split()) == crud.normalize_name(odd),
      (got, crud.normalize_name(odd)))

print("Opening Day: 2027 has begun and Connor Joe (2026) hasn't played yet")
with eng.begin() as c:
    c.execute(text("INSERT INTO player_seasons (player_id, year, team, \"G\") VALUES (30, 2027, 'NYA', 1)"))
rank = lambda: [r.name for r, _ in crud.search_bio_ranked(connection.get_session().__enter__(), Player, "joe", war_version="v2", active_season=2027)]
check("a man who played last season and isn't retired keeps the boost (10+25 = 35, behind 40, ahead of the rest)",
      rank()[:3] == ["Joe Oldtimer", "Joe 100%_Sign", "Connor Joe"], rank()[:4])
key = lambda pid: next(k[2] for r, k in crud.search_bio_ranked(connection.get_session().__enter__(), Player, "joe",
                                                               war_version="v2", active_season=2027) if r.player_id == pid)
check("...his score is WAR + 25", key(2) == -35.0, key(2))
with eng.begin() as c:
    c.execute(text("UPDATE players SET mlb_last_season = 2026 WHERE player_id = 2"))
check("...a retired one doesn't", key(2) == -10.0, key(2))

print("errors")
import main  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
orig = ds.search_player
ds.search_player = lambda q: (_ for _ in ()).throw(RuntimeError("db down"))
r = TestClient(main.app).get("/players/search?name=zzzz-error")
check("a database error is a 503, not '404 No players found'", r.status_code == 503, (r.status_code, r.text))
ds.search_player = orig

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
