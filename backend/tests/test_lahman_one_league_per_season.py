#!/usr/bin/env python3
"""A season row's counts come from one league (scripts/lahman_load.py `season_rows`).

⚠️ THE CHECK THAT MATTERS (found 2026-12-24): Lahman lists a man's Negro Leagues and AL/NL
games of the same year as stints of one season, and the loaders added them all up — Larry
Doby's 1947 Cleveland row read 146 AB, .308, 8 HR instead of 32 AB, .156, 0 HR. Both paths
are covered: the full loader and the one-player repair route in api/main.py.

Doby's and Bankhead's rows are Lahman's own; nelonly01 is Willard Brown's Negro Leagues row on
a made-up id, and traded01 is made up.

Standalone, no pytest. Run: <backend python> backend/tests/test_lahman_one_league_per_season.py
"""
import os
import pathlib
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"    # unreachable on purpose
import lahman_load as L                                      # noqa: E402
import main                                                  # noqa: E402

fails = 0
def check(label, ok):
    global fails
    fails += not ok
    print(("PASS " if ok else "FAIL ") + label)

BAT = "playerID,yearID,stint,teamID,lgID,G,AB,R,H,2B,3B,HR,RBI,SB,CS,BB,SO,IBB,HBP,SH,SF,GIDP\n" + "\n".join((
    "dobyla01,1947,1,NE,NN2,30,114,25,40,10,5,8,41,3,,17,,,0,1,,",      # Negro Leagues, same year
    "dobyla01,1947,2,CLE,AL,29,32,3,5,1,0,0,2,0,0,1,11,,0,0,,2",
    "nelonly01,1947,1,KCM,NAL,48,200,42,75,22,7,6,64,12,,15,,,1,0,,",   # Negro Leagues only: unchanged
    "traded01,1947,1,BRO,NL,10,30,3,9,1,0,1,5,0,0,2,4,,0,1,,1",         # AL and NL: still added up
    "traded01,1947,2,CLE,AL,20,50,6,11,2,1,0,4,1,0,5,7,,1,0,,2")) + "\n"
PIT = "\n".join((
    'playerID,yearID,stint,teamID,lgID,W,L,G,GS,CG,SHO,SV,IPouts,H,ER,HR,BB,SO,BAOpp,ERA,IBB,WP,HBP,BK,BFP,GF,R,SH,SF,GIDP',
    'bankhda01,1947,1,MRS,NAL,1,1,5,3,3,0,0,113,35,18,0,19,34,0.232,4.3,,4,1,0,174,2,22,3,,0',
    'bankhda01,1947,2,BRO,NL,0,0,4,0,0,0,1,30,15,8,1,8,6,0.34,7.2,,1,1,0,54,1,8,,,',
)) + "\n"

with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / "b.csv").write_text(BAT); (d / "p.csv").write_text(PIT)
    L.BATTING_CSV, L.PITCHING_CSV = d / "b.csv", d / "p.csv"
    b, p = L._read_batting_aggregated(), L._read_pitching_aggregated()
    doby = b[("dobyla01", 1947)]
    check("Doby 1947: Cleveland's 32 AB, 5 H, 0 HR only",
          (doby["AB"], doby["H"], doby["HR"], doby["G"], doby["lgID"]) == (32, 5, 0, 29, "AL"))
    n = b[("nelonly01", 1947)]
    check("a year with only Negro Leagues games is untouched", (n["AB"], n["H"], n["lgID"]) == (200, 75, "NAL"))
    t = b[("traded01", 1947)]
    check("an AL/NL trade is still added up", (t["AB"], t["H"], t["teamID"]) == (80, 20, "CLE"))
    bk = p[("bankhda01", 1947)]
    check("Bankhead 1947: Brooklyn's 10 innings and 8 ER only", (bk["IPouts"], bk["ER"], bk["lgID"]) == (30, 8, "NL"))
    one = main._lahman_batting_seasons_for_playerid("dobyla01")
    check("the one-player route agrees: Doby .156", [(s["AB"], s["BA"]) for s in one] == [(32, 0.156)])
    onep = main._lahman_pitching_seasons_for_playerid("bankhda01")
    check("the one-player route agrees: Bankhead 10 IP", [round(s["IP"], 2) for s in onep] == [10.0])

print("FAILED" if fails else "ALL PASS", fails)
sys.exit(1 if fails else 0)
