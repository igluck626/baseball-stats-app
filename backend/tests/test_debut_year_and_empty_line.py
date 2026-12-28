#!/usr/bin/env python3
"""Two nightly fixes from the 2026-12-28 audit.

  • balldontlie's empty line for a man who hasn't played writes no season row (Drew Anderson, last played
    2006, became a 2026 player, and the row came back every night)
  • a rookie's debut year is his first season with games, not balldontlie's year before

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_debut_year_and_empty_line.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", d) for d in ("api", "", "scripts")]
os.environ.pop("DATABASE_URL", None)
os.environ.pop("WAR_VERSION", None)
os.environ.setdefault("BDL_KEY", "test")
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
srv = pgserver.get_server(tempfile.mkdtemp(prefix="debut_year_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
from sqlalchemy import text  # noqa: E402
from database import connection  # noqa: E402
from database.models import Base, Player, Pitcher, PlayerSeason, PitcherSeason  # noqa: E402
import data_service as ds  # noqa: E402
import nightly_update as nu  # noqa: E402
import main  # noqa: E402
Base.metadata.create_all(connection._engine)
Y = ds._current_year()
S = lambda pid, y, g, **k: PlayerSeason(player_id=pid, year=y, team="NYA", G=g, **k)
P = lambda pid, y, g: PitcherSeason(player_id=pid, year=y, team="NYA", G=g)

print("an empty line")
EMPTY = {"id": 1}                                   # no batting figure at all; the parser still adds TB = 0
ZERO = {"batting_gp": 0, "batting_ab": 0, "batting_h": 0, "batting_hr": 0}
RAN = {"batting_gp": 1, "batting_ab": 0, "batting_h": 0, "batting_hr": 0}      # a pinch runner: he played
HIT = {"batting_gp": 3, "batting_ab": 9, "batting_h": 2, "batting_hr": 0}
build = lambda row: nu._build_current_batter_entry(1, 1, Y, bdl_stats=ds._parse_bdl_batter_row(row))
check("no figures → nothing to write", build(EMPTY) is None, build(EMPTY))
check("all zeros, no games → nothing to write", build(ZERO) is None, build(ZERO))
check("one game and nothing else → written", (build(RAN) or {}).get("G") == 1, build(RAN))
check("a real line → written", (build(HIT) or {}).get("H") == 2, build(HIT))
with connection.get_session() as db:
    db.add_all([Player(player_id=i, name=f"Man {i}", bdl_id=1000 + i, mlb_debut=2006) for i in (1, 2)])
    db.add_all([S(1, 2006, 9), S(2, Y - 1, 100)])
    db.commit()
ds._fetch_bdl_batch_stats = lambda ids, year: {i: r for i, r in {1001: EMPTY, 1002: HIT}.items() if i in ids}
main._nightly_phase(lambda db: [1, 2], nu.crud.save_player_seasons, nu._build_current_batter_entry,
                    ds._parse_bdl_batter_row, "batters", Player, Y)
with connection.get_session() as db:
    got = {r.player_id: r.G for r in db.query(PlayerSeason).filter(PlayerSeason.year == Y)}
check("the nightly job gives the retired man no row and the current one his", got == {2: 3}, got)

print("debut years")
with connection.get_session() as db:
    db.add_all([
        Player(player_id=10, name="Rookie", mlb_debut=Y - 1),                            # first games this year
        Player(player_id=11, name="Rookie Dated", mlb_debut=Y - 1, debut=f"{Y}-06-01"),
        Player(player_id=12, name="Veteran", mlb_debut=Y - 5),
        Player(player_id=13, name="October", mlb_debut=Y - 1, debut=f"{Y - 1}-10-01"),   # debuted in a postseason
        Player(player_id=14, name="October Undated", mlb_debut=Y - 1),
        Player(player_id=15, name="Waiting", mlb_debut=Y - 1),                           # on a roster, no games
        Player(player_id=16, name="Two Way", mlb_debut=Y - 1), Pitcher(player_id=16, name="Two Way", mlb_debut=Y - 1),
        Player(player_id=17, name="Pitched Before", mlb_debut=Y - 1), Pitcher(player_id=17, name="Pitched Before", mlb_debut=Y - 1),
        S(10, Y, 5), S(11, Y, 5), S(12, Y, 5), S(12, Y - 5, 5), S(13, Y, 5), S(14, Y, 5), S(15, Y, None),
        P(16, Y, 4), S(17, Y, 1), P(17, Y - 1, 4), P(17, Y, 4)])
    db.commit()
    db.execute(text("INSERT INTO postseason_batting_gamelogs (player_id, source, game_id, game_date, season, round) "
                    "VALUES (14, 'bdl', 'x1', :d, :s, 'WC')"), {"d": f"{Y - 1}-10-01", "s": Y - 1})
    db.commit()
    n = ds.correct_debut_years(db, Y)
    db.commit()
    bat = {r.player_id: r.mlb_debut for r in db.query(Player).filter(Player.player_id >= 10)}
    pit = {r.player_id: r.mlb_debut for r in db.query(Pitcher)}
    again = ds.correct_debut_years(db, Y)
check("a rookie gets this year, with or without a full date", (bat[10], bat[11]) == (Y, Y), bat)
check("both of a man's records are corrected", (bat[16], pit[16]) == (Y, Y), (bat[16], pit[16]))
check("a veteran keeps his year", bat[12] == Y - 5, bat[12])
check("a man who debuted in last year's postseason keeps it", (bat[13], bat[14]) == (Y - 1, Y - 1), (bat[13], bat[14]))
check("a man with no games yet is left alone", bat[15] == Y - 1, bat[15])
check("a man who pitched last year keeps it on both records", (bat[17], pit[17]) == (Y - 1, Y - 1), (bat[17], pit[17]))
check("four rows changed, and none the second time", (n, again) == (4, 0), (n, again))
src = open(main.__file__).read()
check("the nightly runs it after the season lines are complete",
      0 < src.find("data_service.recalculate_batting_rates(db, current_year)") < src.find("data_service.correct_debut_years(db, current_year)"))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
