#!/usr/bin/env python3
"""The yearly Lahman load fills blanks and never replaces what we hold (scripts/lahman_load.py).

Written for the 2026 release: run as it was, the loader would have undone corrected names and
dates, stamped every active player's `mlb_last_season` (NULL = active, so they read as retired),
overwritten corrected standings, and added 2026's postseason series a second time under Lahman's
round names.

Run: <backend python> backend/tests/test_lahman_fill_only.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", p) for p in ("scripts", "api", "")]
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
srv = pgserver.get_server(tempfile.mkdtemp(prefix="lahman_fill_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from database import connection, crud  # noqa: E402
from database.models import Base, Pitcher, Player, PlayerFielding, SeriesPost, TeamSeason  # noqa: E402
import lahman_load as ll  # noqa: E402

Base.metadata.create_all(connection._engine)
with connection.get_session() as db:
    db.add(Player(player_id=1, name="Active Man", mlb_last_season=None, mlb_debut=2020, birth_year=1995, birth_month=5))
    db.add(Player(player_id=2, name="José Corrected", mlb_last_season=1950, death_year=1999, death_month=2, death_day=3,
                  birth_city="Right City"))
    db.add(Player(player_id=3, name="Old Timer", mlb_last_season=1975))
    db.add(Pitcher(player_id=1, name="Active Man", mlb_last_season=None, position="P"))
    db.add(TeamSeason(year=2026, team_id="TBA", franch_id="TBD", team_name="Rays", league="AL", rank=1, G=162, W=99, L=63))
    db.add(SeriesPost(year=2026, round="ALDS", team_id_winner="TBA", team_id_loser="NYA", wins=3, losses=1, ties=0))
    db.commit()

d = tempfile.mkdtemp(prefix="lahman_csv_")


def write(name, text):
    with open(os.path.join(d, name), "w") as f:
        f.write(text)
    return os.path.join(d, name)


ll.CUTOFF_YEAR = 2027
ll.PEOPLE_CSV = write("People.csv",
    "playerID,birthYear,birthMonth,birthDay,birthCity,birthState,birthCountry,deathYear,deathMonth,deathDay,nameFirst,nameLast,"
    "weight,height,bats,throws,debut,finalGame,bbrefID\n"
    "active01,1996,6,7,Town,TX,USA,,,,Active,Man,200,72,R,R,2020-07-24,2026-09-27,active01\n"
    "correct01,1920,1,2,Wrong City,TX,USA,1998,1,1,Jose,Wrong,200,72,L,L,1945-04-20,1949-09-01,correct01\n"
    "oldtime01,1945,1,2,Town,TX,USA,2026,3,4,Old,Timer,200,72,L,L,1965-04-20,1975-09-01,oldtime01\n")
bridge = {"active01": 1, "correct01": 2, "oldtime01": 3}
ll._load_people_info(bridge, {1, 2, 3}, {1})
with connection.get_session() as db:
    a, c, o, p = db.get(Player, 1), db.get(Player, 2), db.get(Player, 3), db.get(Pitcher, 1)
    check("an active player stays active: no last season, no final game, on both sides",
          (a.mlb_last_season, a.final_game, p.mlb_last_season, p.final_game) == (None,) * 4)
    check("a birth date we hold in part isn't stitched from two sources", (a.birth_year, a.birth_month, a.birth_day) == (1995, 5, None))
    check("his blanks are filled", (a.bats, a.height, a.debut, a.birth_city) == ("R", 72, "2020-07-24", "Town"))
    check("a corrected name, birthplace, death date and last season survive",
          (c.name, c.birth_city, c.death_year, c.death_month, c.death_day, c.mlb_last_season)
          == ("José Corrected", "Right City", 1999, 2, 3, 1950))
    check("a new death is filled in, and a retired man's final game", (o.death_year, o.death_month, o.death_day, o.final_game)
          == (2026, 3, 4, "1975-09-01"))

with connection.get_session() as db:
    db.add(Pitcher(player_id=4, name="Only Pitcher", position="SP"))
    db.add(Player(player_id=5, name="Shadow", position=None))
    db.add(Pitcher(player_id=5, name="Shadow", position="RP"))
    db.add_all(PlayerFielding(player_id=i, year=2026, position=pos, G=g) for i, pos, g in
               ((2, "C", 80), (5, "OF", 1)))
    db.get(Player, 2).position = "1B"
    db.add(PlayerFielding(player_id=3, year=1970, position="3B", G=50))
    db.commit()
ll.PEOPLE_CSV = write("People2.csv", open(ll.PEOPLE_CSV).read().splitlines()[0] + "\n"
    "onlypit01,1990,1,2,Town,TX,USA,,,,Only,Pitcher,200,72,R,R,2015-04-20,2020-09-01,onlypit01\n"
    "newman01,2001,1,2,Town,TX,USA,,,,New,Man,200,72,R,R,2026-04-20,2026-09-01,newman01\n")
ll._load_people_info({"onlypit01": 4, "newman01": 6}, {4, 6}, {4, 6})
ll._compute_primary_positions()
with connection.get_session() as db:
    check("a man held as a pitcher only gains no hitter row, and keeps 'SP'",
          db.get(Player, 4) is None and db.get(Pitcher, 4).position == "SP")
    check("a man we don't hold at all is added on the sides he played", db.get(Player, 6) is not None and db.get(Pitcher, 6).position == "P")
    check("a blank position is filled, a held one kept, and a pitcher's shadow row stays blank",
          [db.get(Player, i).position for i in (3, 2, 5)] == ["3B", "1B", None], [db.get(Player, i).position for i in (3, 2, 5)])

ll.TEAMS_CSV = write("Teams.csv",
    "yearID,lgID,teamID,franchID,divID,Rank,G,W,L,R,RA,HR,ERA,attendance,park,name\n"
    "2026,AL,TBA,TBD,E,3,162,98,64,700,600,180,3.50,1500000,Some Park,Tampa Bay Rays\n"
    "2026,NL,NEW,NEW,E,1,162,90,72,701,601,181,3.51,1500001,Park,New Club\n")
ll._load_teams()
with connection.get_session() as db:
    t, n = db.get(TeamSeason, (2026, "TBA")), db.get(TeamSeason, (2026, "NEW"))
    check("standings we hold stay", (t.rank, t.W, t.L, t.team_name, t.last_updated) == (1, 99, 63, "Rays", None),
          (t.rank, t.W, t.L, t.team_name, t.last_updated))
    check("blank team columns are filled", (t.HR, t.ERA, t.attendance, t.park_name) == (180, 3.5, 1500000, "Some Park"))
    check("a club-season we lack is added", n is not None and n.W == 90)

ll.SERIES_POST_CSV = write("SeriesPost.csv",
    "yearID,round,teamIDwinner,lgIDwinner,teamIDloser,lgIDloser,wins,losses,ties\n"
    "2026,ALDS1,TBA,AL,NYA,AL,3,1,0\n2025,WS,LAN,NL,TOR,AL,4,3,0\n")
ll._load_series_post()
with connection.get_session() as db:
    check("2026's series aren't added again under Lahman's round name; a year we lack loads",
          sorted((r.year, r.round) for r in db.query(SeriesPost)) == [(2025, "WS"), (2026, "ALDS")])
    crud.save_team_seasons(db, [{"year": 2026, "team_id": "TBA", "W": 100}])
    check("the nightly's own standings write still replaces", db.get(TeamSeason, (2026, "TBA")).W == 100)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
