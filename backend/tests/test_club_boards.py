#!/usr/bin/env python3
"""Traded seasons on the team- and league-filtered leaderboards (api/club_boards.py).

⚠️ THE CHECKS THAT MATTER (Isaac, 2026-12-02):
  • a team board ranks only what a traded player did FOR THAT CLUB — before,
    his season row (one team) credited the whole season to one club and left
    him off the other. The AL / NL filter splits the same way;
  • a traded season with no reliable club split is left off both clubs' boards;
  • WAR / OPS+ / ERA+ can't be split yet, so a traded season stays off team
    boards for them;
  • a club value is used only where it's known — an unverified column the
    season row has a real value for keeps the line off any board needing it;
  • a board with no team or league filter is unchanged.

Real rows (fixtures/club_boards.json), read-only from production 2026-12-02:
J. D. Martinez 2014-17 (DET → ARI 2017, Retrosheet), Justin Upton 2017
(DET → ANA), Justin Verlander 2017 (DET → HOU), Minnie Minoso 1951 (CLE → CHA,
no breakdown), Jimmy Sheckard 1902 (BLA → BRO, Lahman), Luis Arraez 2026
(SFN → PHI, the live nightly check), with teammates for context. Needs an
embedded Postgres (`pip install pgserver`); FAILS without it.

Standalone, no pytest. Run: <backend python> backend/tests/test_club_boards.py
"""
import contextlib
import copy
import json
import math
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ.setdefault("DATABASE_URL", "postgresql://x@localhost/x")    # unreachable on purpose
os.environ.pop("WAR_VERSION", None)                                # the stored WAR columns
from sqlalchemy import create_engine                               # noqa: E402
from sqlalchemy.orm import sessionmaker                            # noqa: E402
import club_boards                                                 # noqa: E402
import data_service as ds                                          # noqa: E402
from database import connection                                    # noqa: E402
from database.models import (Base, Player, Pitcher, PlayerSeason, PlayerSeasonStint, PlayerSeasonTeam,  # noqa: E402
                             PitcherSeason, PitcherSeasonStint, PitcherSeasonTeam, TeamSeason)

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


FX = json.load(open(os.path.join(HERE, "fixtures", "club_boards.json")))
MARTINEZ, UPTON, CABRERA, VERLANDER, MINOSO, SHECKARD, ARRAEZ = (
    502110, 457708, 408234, 434378, 119176, 122100, 650333)
MODELS = {"players": Player, "pitchers": Pitcher, "player_seasons": PlayerSeason,
          "player_season_stints": PlayerSeasonStint, "player_season_teams": PlayerSeasonTeam,
          "pitcher_seasons": PitcherSeason, "pitcher_season_stints": PitcherSeasonStint,
          "pitcher_season_teams": PitcherSeasonTeam, "team_seasons": TeamSeason}

try:
    import pgserver
except ImportError:
    pgserver = None


def load(fx):
    srv = pgserver.get_server(tempfile.mkdtemp(prefix="club_boards_"), cleanup_mode="stop")
    eng = create_engine(srv.get_uri())
    Base.metadata.create_all(eng)
    with eng.begin() as c:
        for t, m in MODELS.items():
            cols = {col.name for col in m.__table__.columns}
            for r in fx[t]:
                c.execute(m.__table__.insert().values({k: v for k, v in r.items() if k in cols}))
    S = sessionmaker(bind=eng)

    @contextlib.contextmanager
    def get_session():
        s = S()
        try:
            yield s
        finally:
            s.close()
    connection.get_session, connection.db_available = get_session, (lambda: True)
    club_boards._traded_cache.clear()
    club_boards._leagues_cache.update(at=0.0, map={})
    ds._career_cache.clear()
    ds._DISPLAY_SEASON.update(year=None, at=0)
    return eng


def board(stat, year=None, *, mode="season", pitcher=False, team=None, league=None, limit=25):
    r = ds.get_leaderboard(stat=stat, year=year, player_type="pitcher" if pitcher else "batter",
                           mode=mode, limit=limit, team=team, league=league)
    return [(l["player"]["player_id"], l["year"], l["player"]["current_team"], l["value"]) for l in r["leaders"]]


def of(rows, pid, year="any"):
    return [r for r in rows if r[0] == pid and (year == "any" or r[1] == year)]


def club(pid, year, team, table="player_season_teams"):
    return next(r for r in FX[table] if r["player_id"] == pid and r["year"] == year and r["team"] == team)


def season(pid, year, table="player_seasons"):
    return next(r for r in FX[table] if r["player_id"] == pid and r["year"] == year)


if pgserver is None:
    check("pgserver installed (the boards are SQL)", False, "pip install pgserver")
else:
    patched = (connection.get_session, connection.db_available)
    eng = load(FX)
    try:
        print("2017 team boards: J. D. Martinez (DET → ARI) and Justin Upton (DET → ANA)")
        ari = board("HR", 2017, team="ARI")
        check("ARI: Martinez's 29 for Arizona, not his season's 45", of(ari, MARTINEZ) == [(MARTINEZ, 2017, "ARI", 29)],
              of(ari, MARTINEZ))
        det = board("HR", 2017, team="DET")
        check("DET: Martinez's 16 and Upton's 28 for Detroit (both left off before)",
              of(det, MARTINEZ) == [(MARTINEZ, 2017, "DET", 16)] and of(det, UPTON) == [(UPTON, 2017, "DET", 28)], det)
        check("DET order: Upton 28 first; Cabrera and Martinez tie at 16, ties to player_id",
              [r[0] for r in det][:1] == [UPTON]
              and [r[0] for r in det if r[3] == 16] == [CABRERA, MARTINEZ], det)
        laa = board("HR", 2017, team="LAA")
        check("LAA (ANA's franchise): Upton's 7, shown under ANA", of(laa, UPTON) == [(UPTON, 2017, "ANA", 7)], laa)

        print("2017 league boards: the same split")
        nl, al = board("HR", 2017, league="NL"), board("HR", 2017, league="AL")
        check("NL: Martinez's 29 (his Arizona games)", of(nl, MARTINEZ) == [(MARTINEZ, 2017, "ARI", 29)], of(nl, MARTINEZ))
        check("AL: Martinez's 16 (his Detroit games)", of(al, MARTINEZ) == [(MARTINEZ, 2017, "DET", 16)], of(al, MARTINEZ))
        check("AL: Upton's whole 35 — both his clubs were AL, so his season row stands",
              of(al, UPTON) == [(UPTON, 2017, "ANA", 35)], of(al, UPTON))

        print("whole-season stats can't be split yet")
        check("WAR, ARI 2017: Martinez left off", of(board("WAR", 2017, team="ARI"), MARTINEZ) == [])
        check("WAR, NL 2017: left off too (his clubs span two leagues)", of(board("WAR", 2017, league="NL"), MARTINEZ) == [])
        check("WAR, no filter: still there with his season's WAR",
              of(board("WAR", 2017), MARTINEZ) == [(MARTINEZ, 2017, "ARI", season(MARTINEZ, 2017)["WAR"])])
        check("OPS+, DET 2017: Upton left off", of(board("OPS+", 2017, team="DET"), UPTON) == [])

        print("rate stats on the club line, with the board's qualifier on the club's own PA")
        u = club(UPTON, 2017, "DET")
        min_pa = math.ceil(3.1 * 162)
        avg = board("AVG", 2017, team="DET")
        want = round(u["H"] / u["AB"], 3)
        check(f"DET AVG: Upton's Detroit average {want} on {u['PA']} PA (qualifier {min_pa})",
              u["PA"] >= min_pa and of(avg, UPTON) == [(UPTON, 2017, "DET", want)], (u["PA"], of(avg, UPTON)))
        check("ARI OPS: Martinez's 257 Arizona PA don't qualify", of(board("OPS", 2017, team="ARI"), MARTINEZ) == [])
        obp = board("OBP", 2017, team="DET")
        den = u["AB"] + u["BB"] + u["HBP"] + u["SF"]
        check("DET OBP: (H + BB + HBP) / (AB + BB + HBP + SF) on the club line",
              of(obp, UPTON) == [(UPTON, 2017, "DET", round((u["H"] + u["BB"] + u["HBP"]) / den, 3))], of(obp, UPTON))

        print("pitching: Justin Verlander 2017 (DET → HOU)")
        v = club(VERLANDER, 2017, "DET", "pitcher_season_teams")
        era = board("ERA", 2017, pitcher=True, team="DET")
        check(f"DET ERA: his Detroit {round(9 * v['ER'] / v['IP'], 2)} over {v['IP']} IP, ahead of Fulmer's 3.83",
              era[:2] == [(VERLANDER, 2017, "DET", round(9 * v["ER"] / v["IP"], 2)), (605242, 2017, "DET", 3.83)], era)
        hou = board("ERA", 2017, pitcher=True, team="HOU")
        check("HOU ERA: his 34 Houston innings don't qualify (before: his whole-season 3.36 under HOU)",
              of(hou, VERLANDER) == [], hou)
        h = club(VERLANDER, 2017, "HOU", "pitcher_season_teams")
        check("HOU SO: his Houston strikeouts only",
              of(board("SO", 2017, pitcher=True, team="HOU"), VERLANDER) == [(VERLANDER, 2017, "HOU", h["SO"])])

        print("no breakdown: Minnie Minoso 1951 (CLE → CHA)")
        check("CHA: left off (before: his whole season under CHA)", of(board("HR", 1951, team="CHA"), MINOSO) == [])
        check("CLE: left off", of(board("HR", 1951, team="CLE"), MINOSO) == [])
        check("AL: his season row stands (both clubs AL)",
              of(board("HR", 1951, league="AL"), MINOSO) == [(MINOSO, 1951, "CHA", season(MINOSO, 1951)["HR"])])

        print("Lahman: Jimmy Sheckard 1902 (BLA → BRO), no PA recorded by club")
        s = club(SHECKARD, 1902, "BRO")
        lan = board("AVG", 1902, team="LAN")
        check("LAN (Brooklyn): his Brooklyn average, qualified on the plate appearances the clubs record",
              of(lan, SHECKARD) == [(SHECKARD, 1902, "BRO", round(s["H"] / s["AB"], 3))], (s["AB"], of(lan, SHECKARD)))
        check("LAN HR: Brooklyn's 4", of(board("HR", 1902, team="LAN"), SHECKARD) == [(SHECKARD, 1902, "BRO", 4)])
        check("NL HR: the same 4 (BLA was AL)", of(board("HR", 1902, league="NL"), SHECKARD) == [(SHECKARD, 1902, "BRO", 4)])

        print("current season, live: Luis Arraez 2026 (SFN → PHI)")
        st = {r["team"]: r for r in FX["player_season_stints"] if r["player_id"] == ARRAEZ}
        check("PHI AVG: left off — 46 Phillies games can't qualify (before: his whole .310 under PHI)",
              of(board("AVG", 2026, team="PHI"), ARRAEZ) == [] and season(ARRAEZ, 2026)["team"] == "PHI")
        check("PHI HR: his Phillies 2", of(board("HR", 2026, team="PHI"), ARRAEZ) == [(ARRAEZ, 2026, "PHI", st["PHI"]["HR"])])
        check("SFN HR: his Giants 4", of(board("HR", 2026, team="SFN"), ARRAEZ) == [(ARRAEZ, 2026, "SFN", st["SFN"]["HR"])])
        check("NL HR: his season row stands (both clubs NL)",
              of(board("HR", 2026, league="NL"), ARRAEZ) == [(ARRAEZ, 2026, "PHI", season(ARRAEZ, 2026)["HR"])])

        print("all-time and career")
        at = board("HR", mode="all_time", team="DET")
        check("all-time DET: Martinez's 2015 season row and 2017 Detroit line, Upton's Detroit line",
              (MARTINEZ, 2015, "DET", 38) in at and (MARTINEZ, 2017, "DET", 16) in at and (UPTON, 2017, "DET", 28) in at, at)
        car = board("HR", mode="career", team="DET")
        check("career DET: Martinez 23 + 38 + 22 + 16 = 99", of(car, MARTINEZ) and of(car, MARTINEZ)[0][3] == 99,
              of(car, MARTINEZ))
        check("career DET: Upton's 28 though every Detroit season of his was a traded one",
              of(car, UPTON) and of(car, UPTON)[0][3] == 28, of(car, UPTON))
        check("career ARI: Martinez's 29, shown under ARI", of(board("HR", mode="career", team="ARI"), MARTINEZ)
              == [(MARTINEZ, None, "ARI", 29)])
        rows = [season(MARTINEZ, y) for y in (2014, 2015, 2016)]
        d = club(MARTINEZ, 2017, "DET")
        want = (sum(r["H"] for r in rows) + d["H"]) / (sum(r["AB"] for r in rows) + d["AB"])
        ca = of(board("AVG", mode="career", team="DET"), MARTINEZ)
        check("career DET AVG: his Detroit hits over his Detroit at-bats", ca and abs(ca[0][3] - want) < 1e-9, (ca, want))
        cw = of(board("WAR", mode="career", team="DET"), MARTINEZ)
        check("career DET WAR: 2014-16 only (2017 can't be split yet)",
              cw and abs(cw[0][3] - sum(r["WAR"] for r in rows)) < 1e-6, cw)

        print("no filter: unchanged")
        check("2017 HR: Martinez's season 45", of(board("HR", 2017), MARTINEZ) == [(MARTINEZ, 2017, "ARI", 45)])
        check("career HR: Martinez's whole 144",
              of(board("HR", mode="career"), MARTINEZ)[0][3] == sum(season(MARTINEZ, y)["HR"] for y in (2014, 2015, 2016, 2017)))
    finally:
        eng.dispose()

    print("an unverified column the season row has a value for")
    bad = copy.deepcopy(FX)
    for r in bad["player_season_teams"]:
        if r["player_id"] == UPTON:
            r["verified"] = "|".join(c for c in r["verified"].split("|") if c != "HBP")
    eng = load(bad)
    try:
        check("Upton's 2017 season row has HBP > 0", (season(UPTON, 2017)["HBP"] or 0) > 0)
        check("DET OBP: Upton left off (his Detroit HBP isn't known)", of(board("OBP", 2017, team="DET"), UPTON) == [])
        check("DET AVG: still there (AVG doesn't need HBP)", len(of(board("AVG", 2017, team="DET"), UPTON)) == 1)
        check("career DET OBP: left off too", of(board("OBP", mode="career", team="DET"), UPTON) == [])
    finally:
        eng.dispose()
        connection.get_session, connection.db_available = patched

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if results and all(results) else 1)
