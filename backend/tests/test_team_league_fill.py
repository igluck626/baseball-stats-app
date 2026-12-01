#!/usr/bin/env python3
"""The nightly's team / league fill for this season's rows (nightly_update._fill_team_league).

Until 2026-10-21 the Baseball-Reference WAR download set every current-season row's
team and league; nothing replaced it, so a player's first row of a season came out with
neither (Jack Anderson's 2026 pitching row: no team, so no WAR; Yunior Marte's: no
league, so missing from the NL leaderboard filter).

⚠️ THE CHECKS THAT MATTER:
  • a row's team is the player's LAST club in the game logs (last stint), from the same
    side's stints, else the other side's — also over a team the roster sync wrote after
    he moved (Shawn Ross: TOR → PIT, the club he played for; Isaac, option B, 2026-12-01)
  • a row with no stint keeps its team (the roster sync's club for a player yet to play)
  • the roster sync (data_service._apply_team_to_season_rows) no longer relabels a row of
    a player who has played this season; a row with no games yet still takes his club
  • league = the league of the club he last played for (last stint), else of the row's
    own team; a trade across leagues moves it
  • stint codes are Retrosheet's: ANA lands as LAA; a club not in team_seasons is
    skipped (counted), never guessed; city names are never written
  • only the current season is touched, and a second run changes nothing

Synthetic rows on an embedded Postgres (`pip install pgserver`); FAILS without it.
Standalone, no pytest. Run: <backend python> backend/tests/test_team_league_fill.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ.pop("DATABASE_URL", None)

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


try:
    import pgserver
except ImportError:
    pgserver = None
if pgserver is None:
    check("pgserver installed", False, "pip install pgserver")
    sys.exit(1)

srv = pgserver.get_server(tempfile.mkdtemp(prefix="team_league_fill_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from sqlalchemy import create_engine, text                                    # noqa: E402
from database.models import (Base, PlayerSeason, PitcherSeason, PlayerSeasonStint,  # noqa: E402
                             PitcherSeasonStint, TeamSeason)
import nightly_update as nu                                                   # noqa: E402

eng = create_engine(srv.get_uri())
Base.metadata.create_all(eng, tables=[t.__table__ for t in
                                      (PlayerSeason, PitcherSeason, PlayerSeasonStint, PitcherSeasonStint, TeamSeason)])
Y = 2026
CLUBS = {"BOS": "AL", "MIN": "AL", "TOR": "AL", "CHA": "AL", "NYA": "AL", "LAA": "AL",
         "PIT": "NL", "CHN": "NL", "SFN": "NL", "NYN": "NL"}

# (player_id, side, team, league) for this season's rows
ROWS = [
    (1, "pit", None, None),        # Anderson: no team; pitching stints BOS then MIN
    (2, "pit", None, None),        # Kingery: no team, no pitching stint; batting stint CHN
    (2, "bat", "Chicago", "NL"),   # ... his batting row (city name from the old download)
    (3, "bat", "TOR", "NL"),       # moved after the season: roster says TOR, played for PIT
    (4, "bat", "PIT", "AL"),       # CHA then PIT: league must follow the last club
    (5, "pit", "SFN", None),       # placeholder (roster sync): no stint yet
    (6, "pit", None, None),        # Angels: stint code ANA
    (7, "bat", "New York", "AL"),  # city name, stint NYA: left as it is
    (8, "pit", None, None),        # last club not in team_seasons
    (9, "bat", "BOS", "AL"),       # already right
]
STINTS = [
    ("pit", 1, "BOS", 1), ("pit", 1, "MIN", 2), ("bat", 1, "BOS", 1), ("bat", 1, "MIN", 2),
    ("bat", 2, "CHN", 1), ("bat", 3, "PIT", 1), ("bat", 4, "CHA", 1), ("bat", 4, "PIT", 2),
    ("pit", 6, "ANA", 1), ("bat", 7, "NYA", 1), ("pit", 8, "XXX", 1), ("bat", 9, "BOS", 1),
    ("pit", 10, "PIT", 1),
]
with eng.begin() as c:
    for team, lg in CLUBS.items():
        c.execute(TeamSeason.__table__.insert().values(year=Y, team_id=team, league=lg))
        c.execute(TeamSeason.__table__.insert().values(year=Y - 1, team_id=team, league=lg))
    for pid, side, team, lg in ROWS:
        m = PitcherSeason if side == "pit" else PlayerSeason
        c.execute(m.__table__.insert().values(player_id=pid, year=Y, team=team, league=lg))
    c.execute(PitcherSeason.__table__.insert().values(player_id=10, year=Y - 1, team=None, league=None))
    for side, pid, team, order in STINTS:
        m = PitcherSeasonStint if side == "pit" else PlayerSeasonStint
        c.execute(m.__table__.insert().values(player_id=pid, year=Y if pid != 10 else Y - 1, team=team,
                                              stint_order=order))


def row(side, pid, year=Y):
    tbl = "pitcher_seasons" if side == "pit" else "player_seasons"
    with eng.connect() as c:
        return tuple(c.execute(text(f"SELECT team, league FROM {tbl} WHERE player_id=:p AND year=:y"),
                                {"p": pid, "y": year}).one())


s = nu._fill_team_league(Y)
print("filling")
check("a missing team ← the last club (BOS then MIN → MIN, AL)", row("pit", 1) == ("MIN", "AL"), row("pit", 1))
check("with no stint on its own side, the other side's (Kingery's pitching row ← CHN, NL)",
      row("pit", 2) == ("CHN", "NL"), row("pit", 2))
check("a city-name team becomes the last club's code (Chicago → CHN)", row("bat", 2) == ("CHN", "NL"), row("bat", 2))
check("a roster club written after a move gives way to the club he played for (TOR → PIT, NL)",
      row("bat", 3) == ("PIT", "NL"), row("bat", 3))
check("a trade across leagues moves the league (CHA → PIT: AL → NL)", row("bat", 4) == ("PIT", "NL"), row("bat", 4))
check("no stint yet: league from the row's own team (SFN → NL)", row("pit", 5) == ("SFN", "NL"), row("pit", 5))
check("Retrosheet's ANA lands as LAA", row("pit", 6) == ("LAA", "AL"), row("pit", 6))
check("New York + stint NYA → NYA", row("bat", 7) == ("NYA", "AL"), row("bat", 7))
check("a last club not in team_seasons: left empty, counted", row("pit", 8) == (None, None) and s["unplaced"] == 1, (row("pit", 8), s))
check("an already-right row is not counted", row("bat", 9) == ("BOS", "AL"))
check("other seasons untouched", row("pit", 10, Y - 1) == (None, None), row("pit", 10, Y - 1))
check("the counts: 6 teams set, 5 leagues set", s["team_filled"] == 6 and s["league_set"] == 5, s)
s2 = nu._fill_team_league(Y)
check("a second run changes nothing", s2["team_filled"] == 0 and s2["league_set"] == 0, s2)
check("no team_seasons rows for the season: skipped, nothing written",
      nu._fill_team_league(Y + 1) == {"team_filled": 0, "league_set": 0, "unplaced": 0})

print("the roster sync")
from sqlalchemy.orm import Session                                           # noqa: E402
import data_service as ds                                                    # noqa: E402
with eng.begin() as c:
    c.execute(PlayerSeason.__table__.insert().values(player_id=20, year=Y, team="PIT", league="NL", G=55))
    c.execute(PlayerSeasonStint.__table__.insert().values(player_id=20, year=Y, team="PIT", stint_order=1))
    c.execute(PlayerSeason.__table__.insert().values(player_id=21, year=Y, team="PIT", league="NL"))
    c.execute(PitcherSeason.__table__.insert().values(player_id=22, year=Y, team="SFN", league="NL", G=3))
    c.execute(PlayerSeasonStint.__table__.insert().values(player_id=22, year=Y, team="SFN", stint_order=1))
with Session(eng) as db:
    a20 = ds._apply_team_to_season_rows(db, player_id=20, year=Y, abbr="TOR", create_pitcher=False, create_batter=True)
    a21 = ds._apply_team_to_season_rows(db, player_id=21, year=Y, abbr="TOR", create_pitcher=False, create_batter=True)
    a22 = ds._apply_team_to_season_rows(db, player_id=22, year=Y, abbr="NYN", create_pitcher=True, create_batter=False)
    a23 = ds._apply_team_to_season_rows(db, player_id=23, year=Y, abbr="BOS", create_pitcher=True, create_batter=False)
    db.commit()
check("a player who has played keeps his season's club when he moves (PIT stays, nothing reported)",
      row("bat", 20)[0] == "PIT" and a20 == [], (row("bat", 20), a20))
check("a player with no games yet takes his roster club (PIT → TOR)", row("bat", 21)[0] == "TOR" and a21 == ["player_seasons:updated"], (row("bat", 21), a21))
check("a pitching row with a stint on the other side's table counts as played too",
      row("pit", 22)[0] == "SFN" and a22 == [], (row("pit", 22), a22))
check("a new player still gets a placeholder row with his club", row("pit", 23)[0] == "BOS" and a23 == ["pitcher_seasons:created"], a23)

print("the orchestrator")
src = open(os.path.join(HERE, "..", "api", "main.py")).read()
i, j = src.find("nightly_update._update_stints(current_year)"), src.find("nightly_update._fill_team_league(current_year)")
check("the nightly runs it right after the stints are written", 0 < i < j and src.count("_fill_team_league(") == 1, (i, j))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
