#!/usr/bin/env python3
"""The Negro Leagues switch (api/nel_visibility.py): with HIDE_NEGRO_LEAGUES on, user requests read filtered views.

⚠️ THE CHECKS THAT MATTER:
  • off (unset): nothing is made in the database and every request reads the full tables (today's app)
  • on: a player who only played in the Negro Leagues is gone; a player who also played in the majors keeps only those
    seasons; Negro Leagues team-seasons, All-Star selections, fielding and postseason lines are gone; an 1870s
    major-league club that shares a Negro Leagues team id (HAR) is kept
  • only user requests are filtered (GET/HEAD, POST /ask, never /admin), and background work (no request) reads the
    full tables, so the nightly computes and writes from everything
  • a sync route (run in a worker thread) still sees the request's mark, and a pooled connection never carries the
    filter into the next transaction
  • a column added to a table later is picked up (the view is remade); a failure leaves the filter OFF, never an error
Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest. Run: <backend python> backend/tests/test_nel_visibility.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
from fastapi import FastAPI, Request  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
from sqlalchemy import create_engine, text  # noqa: E402

from database.models import Base  # noqa: E402
import nel_visibility as nv  # noqa: E402

srv = pgserver.get_server(tempfile.mkdtemp(prefix="nel_"), cleanup_mode="stop")
eng = create_engine(srv.get_uri())
Base.metadata.create_all(eng, tables=[Base.metadata.tables[t] for t in nv.VIEWS])
nv.install(eng)
MLB, NEL, BOTH = 1, 2, 3                                # a major leaguer, a Negro Leagues-only player, a crossover
with eng.begin() as c:
    for pid, name in ((MLB, "Major Leaguer"), (NEL, "Negro Leaguer"), (BOTH, "Crossover")):
        c.execute(text("INSERT INTO players (player_id, name) VALUES (:p, :n)"), {"p": pid, "n": name})
        c.execute(text("INSERT INTO pitchers (player_id, name) VALUES (:p, :n)"), {"p": pid, "n": name})
    for pid, year, team, lg in ((MLB, 1950, "NY1", "NL"), (NEL, 1942, "KCM", "NAL"), (BOTH, 1947, "NEG", "NN2"),
                                (BOTH, 1951, "NY1", "NL")):
        c.execute(text('INSERT INTO player_seasons (player_id, year, team, league, "G") VALUES (:p, :y, :t, :l, 10)'),
                  {"p": pid, "y": year, "t": team, "l": lg})
        c.execute(text('INSERT INTO player_fielding (player_id, year, position, team, "G") VALUES (:p, :y, \'OF\', :t, 10)'),
                  {"p": pid, "y": year, "t": team})
    for team, year, lg in (("NY1", 1950, "NL"), ("NY1", 1951, "NL"), ("KCM", 1942, "NAL"), ("NEG", 1947, "NN2"),
                           ("HAR", 1876, "NL"), ("HAR", 1920, "NNL")):
        c.execute(text("INSERT INTO team_seasons (team_id, year, league) VALUES (:t, :y, :l)"), {"t": team, "y": year, "l": lg})
    c.execute(text("INSERT INTO player_fielding (player_id, year, position, team, \"G\") VALUES (:p, 1876, 'C', 'HAR', 5)"),
              {"p": MLB})
    c.execute(text("INSERT INTO player_allstar (player_id, year, game_num, team, league) VALUES (:p, 1942, 0, 'KCM', 'WES'),"
                   " (:p, 1939, 0, 'NE', 'NOS'), (:q, 1947, 0, 'NEG', 'SAS'), (:q, 1951, 0, 'NY1', 'NL')"), {"p": NEL, "q": BOTH})
    c.execute(text("INSERT INTO player_hof (player_id, year_inducted, voted_by, category) VALUES (:p, 2006, 'Special Committee', 'Player')"), {"p": NEL})


def q(sql, request=False):
    tok = nv._request.set(request)
    try:
        with eng.begin() as c:
            return [tuple(r) for r in c.execute(text(sql))]
    finally:
        nv._request.reset(tok)


def views_exist():
    return q(f"SELECT count(*) FROM information_schema.views WHERE table_schema = '{nv.SCHEMA}'")[0][0]


print("switch off")
os.environ.pop("HIDE_NEGRO_LEAGUES", None)
st = nv.ensure_views(eng)
check("nothing is made in the database", views_exist() == 0 and st["filtering"] is False, st)
check("a user request reads everything", len(q("SELECT * FROM players", request=True)) == 3)

print("switch on")
os.environ["HIDE_NEGRO_LEAGUES"] = "on"
st = nv.ensure_views(eng)
check(f"the {len(nv.VIEWS)} views are made and filtering is on", views_exist() == len(nv.VIEWS) and st["filtering"], st)
check("search: the Negro Leagues-only player is gone, the crossover stays",
      sorted(r[0] for r in q("SELECT player_id FROM players", True)) == [MLB, BOTH]
      and sorted(r[0] for r in q("SELECT player_id FROM pitchers", True)) == [MLB, BOTH])
check("the crossover keeps only his major-league season",
      q(f"SELECT year FROM player_seasons WHERE player_id = {BOTH}", True) == [(1951,)])
check("no Negro Leagues team-season; the 1876 Hartford club (same id HAR) is kept",
      sorted(q("SELECT team_id, year FROM team_seasons", True)) == [("HAR", 1876), ("NY1", 1950), ("NY1", 1951)])
check("fielding on Negro Leagues team-seasons is gone, the 1876 HAR line kept",
      sorted(q("SELECT player_id, year FROM player_fielding", True)) == [(MLB, 1876), (MLB, 1950), (BOTH, 1951)])
check("East-West and North-South All-Star selections and the hidden player's Hall of Fame row are gone",
      q("SELECT player_id FROM player_allstar", True) == [(BOTH,)] and q("SELECT * FROM player_hof", True) == [])
check("background work (no request) reads the full tables",
      len(q("SELECT * FROM players")) == 3 and len(q("SELECT * FROM player_seasons")) == 4)
with eng.connect() as c:                                        # pooled connection after a filtered transaction
    pass
check("the filter ends with its transaction (pooled connections don't carry it)",
      len(q("SELECT * FROM players", True)) == 2 and len(q("SELECT * FROM players")) == 3)
tok = nv._request.set(True)
with eng.begin() as c:
    c.execute(text('INSERT INTO player_seasons (player_id, year, team, league, "G") VALUES (1, 2099, \'NY1\', \'NL\', 1) '
                   'ON CONFLICT (player_id, year) DO UPDATE SET "G" = 2'))
nv._request.reset(tok)
check("a write inside a user request still reaches the table (through the view)",
      q("SELECT \"G\" FROM player_seasons WHERE year = 2099") == [(1,)])
q("SELECT 1")
with eng.begin() as c:
    c.execute(text("DELETE FROM player_seasons WHERE year = 2099"))

print("which requests")
for m, p, want in (("GET", "/players/2/stats/career", True), ("HEAD", "/", True), ("POST", "/ask", True),
                   ("GET", "/admin/leaderboard-preview", False), ("POST", "/admin/war-nightly", False),
                   ("POST", "/admin", False), ("POST", "/players/search", False)):
    check(f"{m} {p} → {'filtered' if want else 'full'}", nv.applies(m, p) is want)
app = FastAPI()


@app.middleware("http")
async def _mark(request: Request, call_next):
    tok = nv.enter(request.method, request.url.path)
    try:
        return await call_next(request)
    finally:
        nv.leave(tok)


@app.get("/players")
def _players():                                                  # sync: FastAPI runs it in a worker thread
    with eng.begin() as c:
        return sorted(r[0] for r in c.execute(text("SELECT player_id FROM players")))


@app.get("/admin/players")
def _admin_players():
    return _players()


cl = TestClient(app)
check("a sync route in a worker thread sees the request's mark", cl.get("/players").json() == [MLB, BOTH], cl.get("/players").json())
check("an admin route reads everything", cl.get("/admin/players").json() == [MLB, NEL, BOTH])

print("a column added later, and failures")
with eng.begin() as c:
    c.execute(text("ALTER TABLE player_seasons ADD COLUMN new_stat INTEGER"))
check("before the next check the view lacks it", "new_stat" not in [r[0] for r in q(
    "SELECT column_name FROM information_schema.columns WHERE table_schema = 'visible' AND table_name = 'player_seasons'")])
st = nv.ensure_views(eng)
check("ensure_views remakes that view (and only it)", "remade ['player_seasons']" in st["views"] and st["filtering"], st)
check("...and a user request can read the new column", q("SELECT new_stat FROM player_seasons LIMIT 1", True) is not None)
saved = dict(nv.VIEWS)
nv.VIEWS["player_hof"] = "true"                                  # a changed filter, same columns
st = nv.ensure_views(eng)
check("a changed filter remakes its view (same columns)", "remade ['player_hof']" in st["views"]
      and len(q("SELECT * FROM player_hof", True)) == 1, st)
nv.VIEWS["player_hof"] = saved["player_hof"]
check("...and changing it back remakes it again", "remade ['player_hof']" in nv.ensure_views(eng)["views"]
      and q("SELECT * FROM player_hof", True) == [])
check("an unchanged check remakes nothing", nv.ensure_views(eng)["views"] == f"{len(nv.VIEWS)} ok")
nv.VIEWS["player_seasons"] = "no_such_column = 1"
with eng.begin() as c:
    c.execute(text("DROP VIEW visible.player_seasons"))
st = nv.ensure_views(eng)
check("a view that can't be made leaves filtering OFF (users see everything, no errors)",
      st["filtering"] is False and st["views"] == "failed" and len(q("SELECT * FROM players", True)) == 3, st)
check("...and the status shows the error kind only", nv.status().get("error") == "ProgrammingError", nv.status())
nv.VIEWS.clear(); nv.VIEWS.update(saved)
check("fixed, the next check turns it back on", nv.ensure_views(eng)["filtering"] is True)
print("a stray table in the schema")
with eng.begin() as c:
    c.execute(text("CREATE TABLE visible.news_articles (id int)"))
st = nv.ensure_views(eng)
check("a table made in the views' schema by a bare CREATE is reported, filtering stays on, nothing dropped",
      st["filtering"] is True and "STRAY TABLES ['news_articles']" in st["views"]
      and nv.status().get("stray_tables") == ["news_articles"]
      and q("SELECT to_regclass('visible.news_articles') IS NOT NULL")[0][0] is True, (st, nv.status()))
with eng.begin() as c:
    c.execute(text("DROP TABLE visible.news_articles"))
check("...and once it's gone the status no longer mentions it", "stray_tables" not in nv.ensure_views(eng) | nv.status())
src = open(os.path.join(HERE, "..", "api", "news_service.py")).read()
import re  # noqa: E402
bare = [m.group(0) for m in re.finditer(r"(?:TABLE IF NOT EXISTS|INTO|FROM|ON)\s+news_articles\b", src)]
check("news_service names its table public.news_articles in every statement (it runs on user requests)", bare == [], bare)
os.environ.pop("HIDE_NEGRO_LEAGUES")
check("switching off turns filtering off (the views stay, unused)", nv.ensure_views(eng)["filtering"] is False
      and len(q("SELECT * FROM players", True)) == 3)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
