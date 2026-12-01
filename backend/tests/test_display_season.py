#!/usr/bin/env python3
"""The season users see (data_service.display_season) and the nightly's retirement guard across Jan 1.

⚠️ THE CHECKS THAT MATTER:
  • display_season = the latest year with games PLAYED. The new season's placeholder rows (the roster sync creates
    them on Jan 1, no games) don't move it; the first real games do. Before this, "current" was the calendar year
    (every player "retired", current-season screens empty from Jan 1 to Opening Day) or max(year) (/ask — broken by
    the same placeholders).
  • the nightly's retirement guard asks "did he play in the season users see?": on Jan 1 a free agent who played in
    2026 is NOT stamped retired; a man whose last games were in 2024 still is.
  • a roster or injury list that failed part-way means no retirements that night (a missing player may be on the
    page that didn't arrive); activation still runs.

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest. Run: <backend python> backend/tests/test_display_season.py
"""
import datetime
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
srv = pgserver.get_server(tempfile.mkdtemp(prefix="display_season_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
os.environ.setdefault("BDL_KEY", "test-key-not-used")
from sqlalchemy import text  # noqa: E402
from database import connection  # noqa: E402
from database.models import (Base, Player, Pitcher, PlayerSeason, PitcherSeason, BattingGameLog,  # noqa: E402
                             PitchingGameLog)
import data_service as ds  # noqa: E402

eng = connection._engine
Base.metadata.create_all(eng, tables=[t.__table__ for t in (Player, Pitcher, PlayerSeason, PitcherSeason,
                                                             BattingGameLog, PitchingGameLog)])


def fresh():
    ds._DISPLAY_SEASON.update(year=None, at=0.0)
    return ds.display_season()


print("display_season")
with eng.begin() as c:
    c.execute(text("INSERT INTO player_seasons (player_id, year, team, \"G\") VALUES (1, 2025, 'NYA', 150), (1, 2026, 'NYA', 148)"))
check("the latest season with games (2026)", fresh() == 2026, fresh())
with eng.begin() as c:
    c.execute(text("INSERT INTO player_seasons (player_id, year, team) VALUES (1, 2027, 'NYA'), (2, 2027, 'BOS')"))
    c.execute(text("INSERT INTO pitcher_seasons (player_id, year, team, \"G\") VALUES (3, 2027, 'BOS', 0)"))
check("Jan 1: the new season's placeholder rows (no games, or 0) don't move it", fresh() == 2026, fresh())
with eng.begin() as c:
    c.execute(text("UPDATE pitcher_seasons SET \"G\" = 1 WHERE player_id = 3 AND year = 2027"))
check("the first real game of 2027 (a pitcher's) moves it to 2027", fresh() == 2027, fresh())
with eng.begin() as c:
    c.execute(text("UPDATE pitcher_seasons SET \"G\" = 0 WHERE player_id = 3 AND year = 2027"))
ds._DISPLAY_SEASON.update(year=2099, at=__import__("time").time())
check("cached for a while (no query per request)", ds.display_season() == 2099)
check("...then re-read", fresh() == 2026)

print("the retirement guard on Jan 1 (calendar year 2027, no 2027 games anywhere)")
with eng.begin() as c:
    c.execute(text("DELETE FROM player_seasons"))
    c.execute(text("DELETE FROM pitcher_seasons"))
    for pid, name, bdl in ((10, "Free Agent", 1010), (11, "Long Gone", 1011)):
        c.execute(text("INSERT INTO players (player_id, name, bdl_id) VALUES (:p, :n, :b)"), {"p": pid, "n": name, "b": bdl})
    c.execute(text("INSERT INTO player_seasons (player_id, year, team, \"G\") VALUES "
                   "(10, 2026, 'NYA', 120), (11, 2024, 'BOS', 30), (99, 2026, 'SEA', 160)"))
    c.execute(text("INSERT INTO batting_gamelogs (player_id, game_id, game_date, season) VALUES "
                   "(10, 'g1', '2026-09-20', 2026)"))
calls = []


def fake_bdl(path, params):
    calls.append(path)
    if path == "players":
        return {"data": [{"id": b, "active": False} for b in params["player_ids[]"]], "meta": {}}
    if path in ("players/active", "player_injuries"):
        if FAIL_LISTS:
            raise RuntimeError("429 Too Many Requests")
        return {"data": [], "meta": {}}
    raise AssertionError(path)


ds._bdl_get_json = fake_bdl
ds._fetch_bdl_batch_stats = lambda ids, season: {}          # balldontlie reports no games (as in January)
ds._BDL_RATE_LIMIT_SLEEP = 0
FAIL_LISTS = False
ds._DISPLAY_SEASON.update(year=None, at=0.0)
out = ds.sync_player_active_status_from_bdl(2027)["counts"]
with eng.connect() as c:
    last = dict(c.execute(text("SELECT player_id, mlb_last_season FROM players")).fetchall())
check("a free agent who played in 2026 is NOT stamped retired on Jan 1", last[10] is None, (last, out))
check("a man whose last games were in 2024 still is (2024)", last[11] == 2024, (last, out))
check("...counted as one protected, one retired", out["skipped_due_to_gp"] == 1 and out["retired"] == 1, out)

with eng.begin() as c:
    c.execute(text("UPDATE players SET mlb_last_season = NULL"))
FAIL_LISTS = True
out = ds.sync_player_active_status_from_bdl(2027)["counts"]
with eng.connect() as c:
    last = dict(c.execute(text("SELECT player_id, mlb_last_season FROM players")).fetchall())
check("a roster/injury list that failed part-way: nobody is retired that night",
      last == {10: None, 11: None} and out.get("retire_skipped_incomplete_lists") == 2 and out["retired"] == 0, (last, out))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
