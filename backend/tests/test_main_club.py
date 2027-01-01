#!/usr/bin/env python3
"""A retired player is labelled with the club he played the most games for (Isaac, 2026-12-29).

⚠️ THE CHECKS THAT MATTER:
  • his main club, not his last (Ruth: Yankees, not the Boston Braves), in search, by id and on Career leaders
  • a franchise that moved adds up, under the code of his most games there (Aaron: Milwaukee Braves)
  • a traded season is split between its clubs; a hidden league's stint with no season row counts for nothing
  • an active player keeps his CURRENT club, however short his time there
  • a team board keeps the team; a league board counts that league only
  • Award Voting's players carry the same club as search (they had none, so their pages opened with no colour)

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_main_club.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "scripts"), os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


try:
    import pgserver
except ImportError:
    print("  [FAIL] pgserver installed (pip install pgserver)")
    sys.exit(1)

srv = pgserver.get_server(tempfile.mkdtemp(prefix="main_club_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
os.environ.pop("WAR_VERSION", None)

import data_service as ds  # noqa: E402
from database import connection  # noqa: E402
from database.models import (Pitcher, PitcherSeason, Player, PlayerAwardShare, PlayerSeason,  # noqa: E402
                             PlayerSeasonStint, TeamSeason)

connection.init_db()
NOW = ds.display_season()
RUTH, AARON, MAYS, JUDGE, OLDP = 1, 2, 3, 4, 5
with connection.get_session() as db:
    for pid, name in ((RUTH, "Babe Ruth"), (AARON, "Hank Aaron"), (MAYS, "Willie Mays"), (JUDGE, "New Yankee")):
        db.add(Player(player_id=pid, name=name, position="OF", mlb_last_season=None if pid == JUDGE else 1976))
    db.add(Pitcher(player_id=OLDP, name="Old Pitcher", position="P", mlb_last_season=1990))
    db.flush()

    def bat(pid, year, team, lg, g, hr=10):
        db.add(PlayerSeason(player_id=pid, year=year, team=team, league=lg, G=g, HR=hr, AB=4 * g, PA=4 * g, H=g))
    bat(RUTH, 1918, "BOS", "AL", 95); bat(RUTH, 1920, "NYA", "AL", 142); bat(RUTH, 1921, "NYA", "AL", 152)
    bat(RUTH, 1935, "BSN", "NL", 28)
    bat(AARON, 1957, "MLN", "NL", 151); bat(AARON, 1958, "MLN", "NL", 153); bat(AARON, 1970, "ATL", "NL", 150)
    bat(AARON, 1975, "MIL", "AL", 137); bat(AARON, 1976, "MIL", "AL", 200)
    # A traded season: the row says NYN, but 150 of its games were for San Francisco.
    bat(MAYS, 1971, "SFN", "NL", 20); bat(MAYS, 1972, "NYN", "NL", 200)
    for t, g in (("SFN", 150), ("NYN", 50)):
        db.add(PlayerSeasonStint(player_id=MAYS, year=1972, team=t, G=g))
    # A stint in a year with no season row of his (the hidden leagues look like this) counts for nothing.
    for t in ("BBB", "KCM"):
        db.add(PlayerSeasonStint(player_id=MAYS, year=1948, team=t, G=500))
    bat(JUDGE, NOW - 1, "BOS", "AL", 150); bat(JUDGE, NOW, "NYA", "AL", 5)
    db.add(PitcherSeason(player_id=OLDP, year=1988, team="DET", league="AL", G=60, IP=600.0, SO=300))
    db.add(PitcherSeason(player_id=OLDP, year=1990, team="SEA", league="AL", G=10, IP=20.0, SO=10))
    for y in range(1918, 1977):
        for t, lg in (("SFN", "NL"), ("NYN", "NL")):
            db.add(TeamSeason(year=y, team_id=t, league=lg, W=81, L=81))
    for rank, pid in enumerate((JUDGE, AARON, RUTH, OLDP), 1):
        db.add(PlayerAwardShare(player_id=pid, year=NOW, award_id="MVP", league="AL", points_won=100.0 - rank,
                                points_max=420.0, votes_first=0, rank=rank))


def by_id(pid):
    r = ds.get_player_by_id(pid)
    return r["team_code"], r["current_team"]


check("Ruth: the Yankees, not the Boston Braves", by_id(RUTH) == ("NYA", "NYA"), by_id(RUTH))
check("Aaron: the Braves' two cities add up, under Milwaukee", by_id(AARON)[0] == "MLN", by_id(AARON))
check("a traded season is split between its clubs (SFN 170, NYN 50)", by_id(MAYS)[0] == "SFN", by_id(MAYS))
check("active: his current club after 5 games", by_id(JUDGE)[0] == "NYA", by_id(JUDGE))
check("a pitcher's games count", by_id(OLDP)[0] == "DET", by_id(OLDP))
found = ds.search_player("Babe Ruth")[0]
check("search shows the same club", found["team_code"] == "NYA", found["team_code"])
check("...and still his last season", found["latest_season"] == 1935, found["latest_season"])


def board(**kw):
    a = dict(stat="HR", is_batter=True, limit=25, league=None, team=None)
    a.update(kw)
    return {r["player"]["player_id"]: r["player"]["team_code"] for r in ds._leaderboard_career(**a)["leaders"]}


b = board()
check("Career leaders: main club when retired, current when active",
      (b[RUTH], b[AARON], b[MAYS], b[JUDGE]) == ("NYA", "MLN", "SFN", "NYA"), b)
b = board(league="AL")
check("AL board: Aaron's AL club", b[AARON] == "MIL" and b[RUTH] == "NYA", b)
b = board(team="MIL")
check("a team board keeps the team", b == {AARON: "MIL"}, b)

votes = [e["player"] for e in ds.get_award_voting("MVP", NOW, "AL")["entries"]]
check("Award Voting: every player has the club search gives him",
      [(p["team_code"], p["current_team"]) for p in votes] == [by_id(p["player_id"]) for p in votes]
      and [p["team_code"] for p in votes] == ["NYA", "MLN", "NYA", "DET"], [p["team_code"] for p in votes])
check("...and his last season", [p["latest_season"] for p in votes] == [NOW, 1976, 1935, 1990],
      [p["latest_season"] for p in votes])

print(f"{sum(results)}/{len(results)} checks passed")
sys.exit(0 if all(results) else 1)
