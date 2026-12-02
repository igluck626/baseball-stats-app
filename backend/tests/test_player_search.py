#!/usr/bin/env python3
"""Player search (GET /players/search → data_service.search_player → crud.search_bio_ranked).

⚠️ THE CHECKS THAT MATTER:
  • a query of one-letter words ("A J", "a ") matches nobody — it used to match EVERY player (each costing several
    queries: a timeout and a cheap way to load the server)
  • results are ranked, best first: a full-name exact match, then names with a word starting with the query, then the
    latest season played; the old search returned every match in no order ("jo": 1,877 players, 18 s)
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
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
srv = pgserver.get_server(tempfile.mkdtemp(prefix="player_search_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from sqlalchemy import text  # noqa: E402
from database import connection, crud  # noqa: E402
from database.models import Base, Player, Pitcher, PlayerSeason, PitcherSeason  # noqa: E402
import data_service as ds  # noqa: E402

eng = connection._engine
Base.metadata.create_all(eng, tables=[t.__table__ for t in (Player, Pitcher, PlayerSeason, PitcherSeason)]
                         + [Base.metadata.tables[n] for n in ('player_hof',)])
BATTERS = [(1, "Joe Oldtimer", 1890), (2, "Connor Joe", 2026), (3, "Bojo Middle", 2026), (4, "Ken Griffey", 1999),
           (5, "Smith", 1921), (6, "Will Smith", 2026), (7, "Joe 100%_Sign", 2000)]
PITCHERS = [(20, "Jose Pitcher", 2025), (6, "Will Smith", 2026)]
with eng.begin() as c:
    for pid, name, yr in BATTERS:
        c.execute(text("INSERT INTO players (player_id, name) VALUES (:p, :n)"), {"p": pid, "n": name})
        c.execute(text("INSERT INTO player_seasons (player_id, year, team, \"G\") VALUES (:p, :y, 'NYA', 10)"), {"p": pid, "y": yr})
    for pid, name, yr in PITCHERS:
        c.execute(text("INSERT INTO pitchers (player_id, name) VALUES (:p, :n)"), {"p": pid, "n": name})
        c.execute(text("INSERT INTO pitcher_seasons (player_id, year, team, \"G\") VALUES (:p, :y, 'NYA', 10)"), {"p": pid, "y": yr})
    for i in range(100, 180):                       # 80 more "Joe"s, older than everyone above
        c.execute(text("INSERT INTO players (player_id, name) VALUES (:p, :n)"), {"p": i, "n": f"Joe Filler{i}"})


def names(q):
    return [r["name"] for r in ds.search_player(q)]


print("no match-everything")
for q in ("A J", "a ", "  ", "j r"):
    check(f"{q!r} matches nobody", names(q) == [], names(q)[:3])

print("ranked, best first")
jo = names("jo")
check("a word starting with the query, newest first: Connor Joe (2026), Jose Pitcher (2025), Joe 100%_Sign (2000)",
      jo[:3] == ["Connor Joe", "Jose Pitcher", "Joe 100%_Sign"], jo[:5])
check("...before a mid-word match (Bojo) and the long-ago Joe", jo.index("Joe Oldtimer") > 2 and "Bojo Middle" not in jo[:5], jo[:6])
check(f"at most {crud.SEARCH_LIMIT} players", len(jo) == crud.SEARCH_LIMIT, len(jo))
check("batters and pitchers in one list, a two-way record once", names("will smith") == ["Will Smith"], names("will smith"))
sm = names("smith")
check("a one-word query isn't an exact match for a one-name record: Will Smith (2026) before 'Smith' (1921)",
      sm.index("Will Smith") < sm.index("Smith"), sm)
check("name suffixes are ignored: 'Ken Griffey Jr' finds Ken Griffey", names("Ken Griffey Jr") == ["Ken Griffey"])
check("LIKE wildcards are literal: '100%_' finds only the name that has them", names("100%_") == ["Joe 100%_Sign"], names("100%_"))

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
