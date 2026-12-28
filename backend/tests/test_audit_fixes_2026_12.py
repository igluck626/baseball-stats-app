#!/usr/bin/env python3
"""The server fixes from the 2026-12-24 audit.

  • FIP includes hit batters (every 2026 figure left them out); unknown HBP → unknown FIP
  • a hitter who hasn't pitched this year isn't given last year's pitching line again
  • a roster placeholder (team, no games) is not a season of a career, nor his latest season
  • a league-high of 0 leads nothing
  • career OPS comes from unrounded parts
  • career SO/9, BB/9, OPS+ and ERA+ boards; no career K% over strikeouts nobody recorded
  • refreshing a player's streak rows leaves his play-by-play records alone
  • admin tools that would undo the corrections refuse
  • corrected World Series results survive a reload; Retrosheet's club codes find a league

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_audit_fixes_2026_12.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", d) for d in ("api", "", "scripts")]
os.environ.pop("DATABASE_URL", None)
os.environ.pop("WAR_VERSION", None)
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
srv = pgserver.get_server(tempfile.mkdtemp(prefix="audit_fixes_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from sqlalchemy import text  # noqa: E402
from database import connection  # noqa: E402
from database.models import Base, Player, Pitcher, PlayerSeason, PitcherSeason, PitchingGameLog, TeamSeason  # noqa: E402
import data_service as ds  # noqa: E402
Base.metadata.create_all(connection._engine)
Y = ds._current_year()

with connection.get_session() as db:
    db.add_all([Player(player_id=i, name=f"Batter {i}") for i in range(1, 8)])
    db.add_all([Pitcher(player_id=i, name=f"Pitcher {i}") for i in range(11, 18)])
    db.add_all([
        # 1: two seasons whose rounded OBP + SLG overstates OPS, then an empty new season
        PlayerSeason(player_id=1, year=Y - 1, team="NYA", league="AL", G=150, PA=1500, AB=1000, H=300, doubles=50, triples=5,
                     HR=40, BB=100, HBP=3, SF=4, SO=90, SH=0, TB=480, OPS_plus=150.0),
        PlayerSeason(player_id=1, year=Y, team="NYA", league="AL", G=150, PA=500, AB=450, H=120, doubles=20, triples=1,
                     HR=20, BB=45, HBP=1, SF=4, SO=80, SH=0, IBB=0, CS=0, GIDP=0, TB=202, OPS_plus=110.0),
        PlayerSeason(player_id=1, year=Y + 1, team="BOS", source="bdl"),
        # 2: strikeouts never recorded; 3: recorded; 4: a season with no OPS+
        PlayerSeason(player_id=2, year=1886, team="PIT", league="AA", G=300, PA=2000, AB=1900, H=500, BB=50, SO=None, OPS_plus=100.0),
        PlayerSeason(player_id=3, year=1899, team="BRO", league="NL", G=300, PA=2000, AB=1900, H=600, BB=50, SO=6, SF=0, OPS_plus=130.0),
        PlayerSeason(player_id=4, year=1897, team="BRO", league="NL", G=300, PA=2000, AB=1900, H=600, BB=50, SO=60, OPS_plus=None),
    ])
    pit = dict(team="SEA", league="AL", G=30, GS=30, H=150, R=70)
    db.add_all([
        PitcherSeason(player_id=11, year=Y, IP=200.0, HR=20, BB=40, SO=220, ER=60, ERA_plus=140.0, FIP=2.0, **pit),
        PitcherSeason(player_id=11, year=Y - 1, IP=400.0, HR=30, BB=80, SO=400, ER=120, HBP=9, ERA_plus=120.0, FIP=3.33, **pit),
        PitcherSeason(player_id=12, year=Y, IP=100.0, HR=10, BB=20, SO=100, ER=30, FIP=2.5, **pit),
        PitcherSeason(player_id=13, year=Y - 1, team="NYA", G=1, IP=1.0, H=5, ER=6, BB=2, SO=0, HR=1),
        PitcherSeason(player_id=14, year=Y - 1, team="NYA", G=1, IP=1.0, H=5, ER=6, BB=2, SO=0, HR=1),
    ])
    db.add_all([PitchingGameLog(player_id=11, game_id=1, season=Y, game_date=f"{Y}-04-01", IP=6.0, HBP=15, R=70, WP=0, BK=0, CG=0, SHO=0, GF=0, BFP=800),
                PitchingGameLog(player_id=12, game_id=1, season=Y, game_date=f"{Y}-04-01", IP=6.0, HBP=None),
                PitchingGameLog(player_id=14, game_id=2, season=Y, game_date=f"{Y}-04-02", IP=1.0)])
    db.add_all([TeamSeason(team_id=t, year=y, league=lg) for t, y, lg in
                (("ML4", 1993, "AL"), ("ML1", 1954, "NL"), ("LAA", 2012, "AL"), ("MIL", 2005, "NL"))])
    db.commit()

print("FIP")
with connection.get_session() as db:
    ds.recalculate_pitching_counting(db, Y); ds.recalculate_pitching_fip(db, Y); db.commit()
    fip = {(r.player_id, r.year): r.FIP for r in db.query(PitcherSeason)}
want = round((13 * 20 + 3 * (40 + 15) - 2 * 220) / 200 + 3.10, 2)
check("hit batters count", fip[(11, Y)] == want, (fip[(11, Y)], want))
check("unknown HBP → unknown FIP", fip[(12, Y)] is None, fip[(12, Y)])
check("a past season is left alone", fip[(11, Y - 1)] == 3.33)
line = {"G": 1, "IP": 10.0, "ER": 3, "HR": 1, "BB": 2, "SO": 9}
check("the season-line builder sets no FIP without HBP", "FIP" not in ds._build_pitcher_season_entry(1, Y, mlb_api_stats=line))

print("last year's pitching line again")
with connection.get_session() as db:
    last = ds._carried_over_pitching(db, Y)
same = {"G": 1, "IP": 1.0, "ER": 6, "H": 5, "BB": 2, "SO": 0}
check("the same line, no game this year → skipped", ds._is_carried_over(same, last.get(13)))
check("the same line, but he did pitch this year → kept", not ds._is_carried_over(same, last.get(14)))
check("a different line → kept", not ds._is_carried_over({**same, "ER": 2}, last.get(13)))

# The same, through the two jobs that write season rows on the server: the nightly's own loop
# (main._nightly_phase) and the afternoon catch-up. balldontlie's answer is stubbed.
import main  # noqa: E402
import nightly_update as nu  # noqa: E402
with connection.get_session() as db:
    for pid, bdl in ((13, 913), (14, 914), (16, 916)):
        db.get(Pitcher, pid).bdl_id = bdl
    db.commit()
_old = {"pitching_gp": 1, "pitching_gs": 0, "pitching_w": 0, "pitching_l": 0, "pitching_sv": 0, "pitching_ip": 1.0,
        "pitching_h": 5, "pitching_er": 6, "pitching_bb": 2, "pitching_k": 0, "pitching_hr": 1}
_saved = (ds._fetch_bdl_batch_stats, ds._get_bdl_key)
ds._fetch_bdl_batch_stats = lambda ids, season: {b: dict(_old) for b in ids}
ds._get_bdl_key = lambda: "test"
_seasons = lambda: {r.player_id for r in connection.get_session().__enter__().query(PitcherSeason).filter_by(year=Y)}
_before = _seasons()


def _clear():
    with connection.get_session() as db:
        db.query(PitcherSeason).filter(PitcherSeason.year == Y, PitcherSeason.player_id.in_([13, 14, 16])).delete()
        db.commit()


for job, run in (
        ("nightly", lambda: main._nightly_phase(lambda db: [13, 14, 16], nu.crud.save_pitcher_seasons, nu._build_current_pitcher_entry,
                                                ds._parse_bdl_pitcher_row, "pitchers", Pitcher, Y)),
        ("catch-up", nu.run_catchup_update)):
    run()
    wrote = _seasons() - _before
    # 13: last year's line, no game this year. 14: the same line but he has pitched this year.
    # 16: no season last year, so the line can only be this year's.
    check(f"{job}: last year's line isn't saved as this year's; the other two are", wrote == {14, 16}, wrote)
    _clear()

# The same for batting: a pitcher who batted once last year got that at-bat again.
from database.models import BattingGameLog  # noqa: E402
BATTERS = [21, 22, 23]
with connection.get_session() as db:
    db.add_all([Player(player_id=i, name=f"Batter {i}", bdl_id=900 + i) for i in BATTERS])
    db.commit()
    db.add_all([PlayerSeason(player_id=i, year=Y - 1, team="NYA", G=30, PA=1, AB=1, R=0, H=0, HR=0, RBI=0, BB=0, SO=1)
                for i in (21, 22)])
    # 21 only pitched this year (a line with no plate appearance); 22 batted this year too
    db.add_all([BattingGameLog(player_id=21, game_id=1, season=Y, game_date=f"{Y}-04-01", PA=0, AB=0, BB=0),
                BattingGameLog(player_id=22, game_id=1, season=Y, game_date=f"{Y}-04-01", PA=1, AB=1, BB=0)])
    db.commit()
_bat = {"batting_gp": 1, "batting_ab": 1, "batting_r": 0, "batting_h": 0, "batting_hr": 0, "batting_rbi": 0,
        "batting_bb": 0, "batting_so": 1}
ds._fetch_bdl_batch_stats = lambda ids, season: {b: dict(_bat) for b in ids}


def _bat_seasons():
    with connection.get_session() as db:
        return {r.player_id for r in db.query(PlayerSeason).filter(PlayerSeason.year == Y, PlayerSeason.player_id.in_(BATTERS))}


for job, run in (
        ("nightly", lambda: main._nightly_phase(lambda db: BATTERS, nu.crud.save_player_seasons, nu._build_current_batter_entry,
                                                ds._parse_bdl_batter_row, "batters", Player, Y)),
        ("catch-up", nu.run_catchup_update)):
    run()
    check(f"{job}: last year's at-bat isn't saved as this year's; the other two are", _bat_seasons() == {22, 23}, _bat_seasons())
    with connection.get_session() as db:
        db.query(PlayerSeason).filter(PlayerSeason.year == Y, PlayerSeason.player_id.in_(BATTERS)).delete()
        db.commit()
# leave nothing behind for the checks below
with connection.get_session() as db:
    db.query(BattingGameLog).filter(BattingGameLog.player_id.in_(BATTERS)).delete()
    db.query(PlayerSeason).filter(PlayerSeason.player_id.in_(BATTERS)).delete()
    db.query(Player).filter(Player.player_id.in_(BATTERS)).delete()
    db.commit()
ds._fetch_bdl_batch_stats, ds._get_bdl_key = _saved

print("careers")
ds._DISPLAY_SEASON.update(year=None, at=0)
c = ds.get_career_stats(1)
check("the empty season isn't in the career", [s["year"] for s in c["seasons"]] == [Y - 1, Y] and c["career_totals"]["seasons"] == 2,
      [s["year"] for s in c["seasons"]])
with connection.get_session() as db:
    team, _, latest = ds._latest_team_info(db, 1, pitcher=False)
check("...it still gives his new club, and his latest season is the current one", (team, latest) == ("BOS", Y), (team, latest))
obp, slg = (420 + 145 + 4) / (1450 + 145 + 4 + 8), 682 / 1450
check("career OPS from unrounded parts", c["career_totals"]["OPS"] == round(obp + slg, 3), (c["career_totals"]["OPS"], obp + slg))
check("a 0 never leads", all(c["seasons"][1]["leaders"].get(k) is None for k in ("CS", "GIDP", "IBB", "SH")), c["seasons"][1]["leaders"])
check("...a real high still does", c["seasons"][1]["leaders"].get("HR") == "majors", c["seasons"][1]["leaders"])

print("career boards")


def board(stat, batter):
    r = ds._leaderboard_career(stat=stat, is_batter=batter, limit=10, league=None, team=None)
    return [(x["player"]["player_id"], round(x["value"], 4)) for x in r["leaders"]]


ds._CAREER_MIN_IP, keep = 500, ds._CAREER_MIN_IP
check("SO/9", board("SO/9", False) == [(11, round(620 * 9 / 600, 4))], board("SO/9", False))
check("BB/9", board("BB/9", False) == [(11, round(120 * 9 / 600, 4))], board("BB/9", False))
check("ERA+ weighted by earned runs", board("ERA+", False) == [(11, round((140 * 60 + 120 * 120) / 180, 1))], board("ERA+", False))
check("OPS+ weighted by PA; a season without one leaves the career off",
      board("OPS+", True) == [(1, 140.0), (3, 130.0), (2, 100.0)], board("OPS+", True))
check("the OPS+ board equals the player page", dict(board("OPS+", True))[1] == c["career_totals"]["OPS_plus"])
check("K%: never-recorded strikeouts are left out", [p for p, _ in board("K%", True)] == [3, 4, 1], board("K%", True))
ds._CAREER_MIN_IP = keep

print("records, admin tools, loaders")
import main  # noqa: E402
with connection._engine.begin() as cx:
    for m in ("hitting_streak", "consecutive_sb", "scoreless_streak"):
        cx.execute(text("INSERT INTO game_unit_leaderboard (player_id, role, metric, \"window\", season, event, value) "
                        "VALUES (1, 'bat', :m, 0, 2026, '', 9)"), {"m": m})
    cx.execute(text(main._DELETE_GAMELOG_BOARDS_SQL), {"pid": 1})
    left = sorted(r[0] for r in cx.execute(text("SELECT metric FROM game_unit_leaderboard")))
check("a nightly refresh keeps play-by-play records", left == ["consecutive_sb", "scoreless_streak"], left)
from fastapi import HTTPException  # noqa: E402


def code(fn, *a, **k):
    try:
        fn(*a, **k)
    except HTTPException as e:
        return e.status_code
    return 200


check("reset-player-season refuses a past season", code(main.admin_reset_player_season, 1, season=Y - 1, team_code="NYA") == 409)
check("recalculate-batting-rates refuses a past season", code(main.admin_recalculate_batting_rates, season=1950, player_id=None) == 409)
check("...and runs on the current one", code(main.admin_recalculate_batting_rates, season=Y, player_id=None) == 200)
check("ingest-retrosheet refuses every season at once, and a corrected one",
      (code(main.start_ingest_retrosheet, year=None), code(main.start_ingest_retrosheet, year=1923)) == (409, 409))
check("reset-db is retired", code(main.admin_reset_db) == 410)
check("lahman-load needs its confirm phrase", code(main.start_lahman_load, confirm=None) == 409)
check("reload-player-lahman refuses a player who has seasons", code(main.admin_reload_player_lahman, 3) == 409)
import lahman_load  # noqa: E402
import retrosheet_ingest  # noqa: E402
saved = []
lahman_load.crud.save_series_post = lambda db, chunk: saved.extend(chunk)
lahman_load._load_series_post()
ws = {r["year"]: (r["wins"], r["losses"], r["ties"]) for r in saved if r["round"] == "WS"}
check("2013 is 4-2; 1907, 1912 and 1922 have their tie; others as in the file",
      [ws[y] for y in (2013, 1907, 1912, 1922, 2014)] == [(4, 2, 0), (4, 0, 1), (4, 3, 1), (4, 0, 1), (4, 3, 0)], ws[2013])
with connection.get_session() as db:
    lm = retrosheet_ingest._load_league_map(db)
check("MIL 1993, MLN 1954 and ANA 2012 find their league; MIL 2005 keeps its own",
      [lm.get(k) for k in (("MIL", 1993), ("MLN", 1954), ("ANA", 2012), ("MIL", 2005))] == ["AL", "NL", "AL", "NL"], lm)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
