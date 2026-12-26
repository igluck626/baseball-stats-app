#!/usr/bin/env python3
"""Cells Retrosheet leaves blank are unknown, never 0; and Ask's team boards use the club lines.

  • the loader stores a blank ER / SO / RBI, and a 0-pitch outing, as NULL (it stored 0: every
    1904-1908 pitcher had a 0.00 ERA in box scores and game logs, and Oscar Jones a 41-start
    quality-start streak)
  • a window, a box score and a quality-start streak never read an unknown ER as 0
  • a start is GS, else Retrosheet's seq = 1
  • the season loader leaves a statistic nobody kept that year (steals in 1884) unknown
  • a position player who pitches for the first time gets a pitcher record, so the refresh covers him
  • Ask's team boards credit whole seasons from the season table and traded ones by club

Embedded Postgres (pgserver). Run: <backend python> backend/tests/test_unrecorded_cells.py
"""
import datetime
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", d) for d in ("api", "", "scripts")]
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
srv = pgserver.get_server(tempfile.mkdtemp(prefix="unrecorded_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from database import connection  # noqa: E402
from database.models import (Base, BattingGameLog, Pitcher, PitcherSeason, PitcherSeasonTeam, PitchingGameLog,  # noqa: E402
                             Player, TeamSeason)
import data_service as ds  # noqa: E402
import main  # noqa: E402
import retrosheet_gamelogs as rg  # noqa: E402
Base.metadata.create_all(connection._engine)

print("loader")
base = {"season.phase": "R", "game.source": "box", "game.key": "BSN190405010", "game.date": "1904-05-01", "team.key": "BSN",
        "team.alignment": "1", "opponent.key": "NY1", "slot": "9", "seq": "1", "person.key": "a", "B_G": "1", "B_AB": "3",
        "B_H": "1", "B_SB": "0", "P_G": "1", "P_GS": "1", "P_OUT": "27", "P_TBF": "33", "P_H": "7", "P_R": "4", "P_BB": "1",
        "P_SO": "5"}
rows = [base, {**base, "person.key": "b", "seq": "2", "P_ER": "0", "B_SO": "0", "B_RBI": "0", "B_CS": "0", "P_PITCH": "0", "P_STRIKE": "0"},
        {**base, "person.key": "c", "seq": "3", "P_ER": "2", "P_TBF": "0", "P_OUT": "0", "P_PITCH": "0", "P_STRIKE": "0"}]
cols = sorted({k for r in rows for k in r})
csv_text = "\n".join([",".join(cols)] + [",".join(r.get(c, "") for c in cols) for r in rows])
got = {}
rg._download_csv = lambda url: csv_text if "playing" in url else None
rg._write = lambda model, rows_, **k: got.update({model.__tablename__: {r["player_id"]: r for r in rows_}}) or len(rows_)
rg._ingest_year(1904, {"a": 1, "b": 2, "c": 3}, None, None)
bat, pit = got["batting_gamelogs"], got["pitching_gamelogs"]
check("blank ER, SO, RBI → unknown", (pit[1]["ER"], bat[1]["SO"], bat[1]["RBI"]) == (None,) * 3)
check("a recorded 0 stays 0", (pit[2]["ER"], bat[2]["SO"], bat[2]["RBI"]) == (0,) * 3)
check("0 pitches to a man who faced batters → unknown; to nobody → 0",
      (pit[2]["pitches"], pit[2]["strikes"], pit[3]["pitches"]) == (None, None, 0))

print("season loader")
import lahman_load as ll  # noqa: E402
agg = {"stint": 1, "teamID": "CHN", "lgID": "NL", "G": 100, "AB": 400, "R": 50, "H": 120, "2B": 20, "3B": 5, "HR": 5, "RBI": 0.0, "SB": 0.0,
       "CS": 0.0, "BB": 30, "SO": 20.0, "IBB": 0.0, "HBP": 0.0, "SH": 0.0, "SF": 0.0, "GIDP": 0.0}
old, new = ll._batting_season(1884, dict(agg)), ll._batting_season(1954, dict(agg))
check("1884: no steals, sacrifices or double plays on record → unknown", [old[k] for k in ("SB", "CS", "IBB", "SH", "SF", "GIDP")] == [None] * 6, old)
check("...rates unchanged, and a recorded column keeps its 0", (old["OBP"], old["HBP"]) == (new["OBP"], 0), old)
check("1954: every 0 is a 0", [new[k] for k in ("SB", "CS", "IBB", "SH", "SF", "GIDP")] == [0] * 6)
check("a known value is never blanked", ll.blank_unrecorded({"year": 1884, "league": "NL", "SB": 3}, "bat")["SB"] == 3)
check("Negro Leagues seasons are left as they are", ll.blank_unrecorded({"year": 1940, "league": "NN2", "SF": 0}, "bat")["SF"] == 0)

agg = dict(agg, SB=3.0, HBP=0.0, RBI=0.0)
ll.note_blanks(agg, {"RBI": "", "HBP": "0", "SB": "3"})
old = ll._batting_season(1884, agg)
check("1884, his club kept no RBI: blank → unknown, a written 0 stays 0", (old["RBI"], old["HBP"], old["SB"]) == (None, 0, 3), old)
check("a blank from 1898 on is left to Retrosheet's games", ll._batting_season(1920, agg)["RBI"] == 0)

print("reading unknown earned runs")
D = datetime.date
with connection.get_session() as db:
    db.add_all([Player(player_id=1, name="Home Man"), Player(player_id=2, name="Away Man")])
    db.add_all([Pitcher(player_id=i, name=f"Pitcher {i}") for i in (11, 12, 21, 22, 23)])
    log = lambda pid, day, er, seq=1, gs=None, ip=9.0, ha="H", res="W": PitchingGameLog(
        player_id=pid, game_id=f"retro-BSN190405{day:02d}0", game_date=D(1904, 5, day), season=1904, opponent="NY1" if ha == "H" else "BSN",
        home_away=ha, result=res, IP=ip, H=5, R=4, ER=er, BB=1, SO=4, HR=0, HBP=0, seq=seq, slot=9, GS=gs)
    db.add_all([log(11, d, None) for d in range(1, 6)] + [log(11, d, 2) for d in range(6, 9)]
               + [log(12, 1, 1, ha="A", res="L"), log(12, 2, 1), log(12, 3, 2, seq=2, ip=7.0), log(12, 4, 1, seq=1, gs=0, ip=1.0), log(12, 5, 0)])
    db.add_all([BattingGameLog(player_id=1, game_id="retro-BSN190405010", game_date=D(1904, 5, 1), season=1904, opponent="NY1", home_away="H",
                               result="W", team_score=5, opp_score=4, AB=4, H=2, R=1, HR=0, doubles=0, triples=0, BB=0, SO=None, RBI=None, slot=1, seq=1),
                BattingGameLog(player_id=2, game_id="retro-BSN190405010", game_date=D(1904, 5, 1), season=1904, opponent="BSN", home_away="A",
                               result="L", team_score=4, opp_score=5, AB=4, H=2, R=1, HR=0, doubles=0, triples=0, BB=0, SO=1, RBI=0, slot=1, seq=1)])
    db.add_all([TeamSeason(team_id=t, year=1904, league="NL", team_name=t) for t in ("BSN", "NY1", "BRO")])
    season = lambda pid, yr, team, w, **k: PitcherSeason(player_id=pid, year=yr, team=team, league="NL", G=30, GS=30, IP=250.0, W=w, L=10, SV=0,
                                                        ER=80, H=200, BB=50, SO=100, HR=2, source="retrosheet", **k)
    db.add_all([season(21, 1904, "BRO", 25), season(22, 1904, "BRO", 20), season(23, 1904, "BSN", 15), season(23, 1903, "BRO", 7)])
    club = lambda pid, o, team, w: PitcherSeasonTeam(player_id=pid, year=1904, stint_order=o, team=team, source="lahman", verified="W|G", W=w, G=15)
    db.add_all([club(22, 1, "BSN", 8), club(22, 2, "BRO", 12), club(23, 1, "BRO", 9), club(23, 2, "BSN", 6)])
    db.commit()
g11, g12 = main._daily_pitching_games(11, 1904), main._daily_pitching_games(12, 1904)
check("five unknown starts then three good ones → a streak of 3", main._longest_pitcher_streak(g11, "quality_start")[0] == 3,
      main._longest_pitcher_streak(g11, "quality_start")[0])
check("a reliever by seq, and a non-starter by GS, are skipped", main._longest_pitcher_streak(g12, "quality_start")[0] == 3,
      main._longest_pitcher_streak(g12, "quality_start")[0])
line = main._pitcher_stat_line(g11)
check("a line with an unknown ER has no ER or ERA, but keeps its wins", (line["ER"], line["ERA"], line["W"]) == (None, None, 8), line)
check("...and a known one has both", main._pitcher_stat_line(g12)["ER"] == 5)
w = ds.get_pitching_gamelog_response(11, 1904)
check("game-log windows: season unknown, last 3 games known... last 5 not",
      (w["splits"]["season"]["ERA"], ds._aggregate_pitching_window(w["games"][:3])["ERA"], w["splits"]["last_5"]["ER"]) == (None, 2.0, None))
check("batting window: unknown SO and RBI", [ds.get_batting_gamelog_response(1, 1904)["splits"]["season"][k] for k in ("SO", "RBI", "H")] == [None, None, 2])
check("...known ones stay", [ds.get_batting_gamelog_response(2, 1904)["splits"]["season"][k] for k in ("SO", "RBI")] == [1, 0])
box = main.historical_boxscore(main._synthetic_game_pk("retro-BSN190405010"))["teams"]
h, a = box["home"]["players"]["ID11"], box["away"]["players"]["ID12"]
check("box score: no 0.00 ERA for an unknown", (h["stats"]["pitching"]["earnedRuns"], h["stats"]["pitching"]["era"],
                                               h["seasonStats"]["pitching"]["era"]) == (None, "-.--", None), h)
check("...and the known one reads 1.00", (a["stats"]["pitching"]["era"], a["seasonStats"]["pitching"]["era"]) == ("1.00", "1.00"))

gl = main._daily_games(1) + [{**main._daily_games(2)[0], "season": 1910, "unknown": frozenset()}]
check("a season with unrecorded RBI is left out of RBI spans, not of hits spans",
      (main._recorded_seasons({1904, 1910}, gl, "RBI"), main._recorded_seasons({1904, 1910}, gl, "H")) == ({1910}, {1904, 1910}))
check("a batting line with unrecorded RBI and SO shows neither", [main._stat_line(gl)[k] for k in ("RBI", "SO", "H")] == [None, None, 4])
check("a pitcher's own strikeouts are always recorded", main._recorded_seasons({1904}, g11, "K", "pit") == {1904})

print("position players who pitched")
with connection.get_session() as db:
    db.get(Player, 2).bdl_id, db.get(Player, 2).position, db.get(Player, 2).birth_year = 902, "OF", 1996
    db.add(PitchingGameLog(player_id=2, game_id="77", game_date=D(2026, 6, 1), season=2026, IP=1.0, ER=2, H=3))
    db.commit()
    before = ds.pitcher_ids_to_refresh(db, 2025)
    ids = ds.pitcher_ids_to_refresh(db, 2026)
    p = db.get(Pitcher, 2)
    got = (2 in before, 2 in ids, p.name, p.position, p.bdl_id, p.birth_year)
check("he joins the pitchers the refresh covers, with his own details", got
      == (False, True, "Away Man", "P", 902, 1996))
with connection.get_session() as db:
    check("...once, and everyone with a pitching season stays covered", ds.pitcher_ids_to_refresh(db, 2026) == ids and {21, 22, 23} <= set(ids), ids)

print("Ask's team boards")
b = lambda **k: [(x["mlbam_id"], x["count"]) for x in main._run_season_leaderboard("W", "pit", team_codes=["BRO"], team_display="Dodgers", **k)["leaders"]]
check("one season: whole seasons, and the club's part of traded ones", b(season=1904) == [(21, 25), (22, 12), (23, 9)], b(season=1904))
check("all time adds his other seasons there", b() == [(21, 25), (23, 16), (22, 12)], b())
r = main._run_season_leaderboard("W", "pit", team_codes=["BRO"], season=1904)["leaders"][0]
check("a pitcher with no batter record still has his name", r["player_name"] == "Pitcher 21", r["player_name"])
parts = {"H": 10, "doubles": 2, "triples": 1, "HR": 3}
check("singles, total bases, extra-base hits", [main._club_line_count(parts, c, "") for c in ("1B", "TB", "XBH")] == [4, 23, 6])
check("...unknown when a part is", main._club_line_count({**parts, "HR": None}, "TB", "") is None)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
