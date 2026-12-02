#!/usr/bin/env python3
"""Season-so-far figures for one game of a doubleheader (/players/{id}/batter-stats-at-date and
/pitcher-record-at-date with `game_start`).

⚠️ THE CHECKS THAT MATTER:
  • game 1's box score counts only games up to game 1: game 2's home run and decision are not in its "(N)" or W-L
  • game 2's counts both
  • `includes_today` is about THIS game: game 1 being in no longer tells game 2's box score "already counted", so the
    app still adds game 2's events while game 2 isn't in yet
  • without `game_start` (installed apps) the answers are exactly as before (everything through the date)

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_at_date_doubleheader.py
"""
import contextlib
import datetime
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"          # unreachable on purpose
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import pgserver  # noqa: E402
from sqlalchemy import create_engine, text  # noqa: E402
from sqlalchemy.orm import sessionmaker  # noqa: E402
import main  # noqa: E402
from database.models import BattingGameLog, PitchingGameLog  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

srv = pgserver.get_server(tempfile.mkdtemp(prefix="dh_at_date_"), cleanup_mode="stop")
eng = create_engine(srv.get_uri())
BattingGameLog.__table__.create(eng)
PitchingGameLog.__table__.create(eng)
Session = sessionmaker(bind=eng)


@contextlib.contextmanager
def session():
    s = Session()
    try:
        yield s
    finally:
        s.close()


main.connection.get_session = session
main.connection.db_available = lambda: True
G1, G2 = "2026-08-29T17:05:00+00:00", "2026-08-29T23:10:00+00:00"
with eng.begin() as c:
    for gid, d, start, hr in (("bdl-1", "2026-08-28", "2026-08-28T23:05:00+00:00", 1),
                              ("bdl-2", "2026-08-29", G1, 1),
                              ("bdl-3", "2026-08-29", G2, 1)):
        c.execute(text("INSERT INTO batting_gamelogs (player_id, game_id, game_date, game_start, season, \"AB\", \"BB\", \"HR\", doubles, triples) "
                       "VALUES (7, :g, :d, :s, 2026, 4, 0, :hr, 0, 0)"), {"g": gid, "d": d, "s": start, "hr": hr})
    for gid, d, start, w in (("bdl-2", "2026-08-29", G1, 1), ("bdl-3", "2026-08-29", G2, 1)):
        c.execute(text("INSERT INTO pitching_gamelogs (player_id, game_id, game_date, game_start, season, \"W\", \"L\", \"SV\", result) "
                       "VALUES (8, :g, :d, :s, 2026, :w, 0, 0, 'W')"), {"g": gid, "d": d, "s": start, "w": w})

c = TestClient(main.app)


def bat(**q):
    return c.get("/players/7/batter-stats-at-date", params={"game_date": "2026-08-29", **q}).json()


def pit(**q):
    return c.get("/players/8/pitcher-record-at-date", params={"game_date": "2026-08-29", **q}).json()


print("game 1 of the doubleheader")
b1 = bat(game_start=G1)
check("home runs through game 1: 2, not 3 (game 2's isn't counted)", b1["home_runs"] == 2, b1)
check("includes_today: game 1 is in", b1["includes_today"] is True, b1)
p1 = pit(game_start=G1)
check("pitcher's record through game 1: 1 win, not 2", p1["wins"] == 1, p1)

print("game 2")
b2 = bat(game_start=G2)
check("home runs through game 2: all 3", b2["home_runs"] == 3, b2)
p2 = pit(game_start="2026-08-29T23:10:00Z")
check("pitcher's record through game 2: 2 wins (a 'Z' start time reads the same)", p2["wins"] == 2, p2)

print("game 2 not in yet (only game 1 written)")
with eng.begin() as conn:
    conn.execute(text("DELETE FROM batting_gamelogs WHERE game_id = 'bdl-3'"))
b2n = bat(game_start=G2)
check("includes_today is false for game 2, so the app adds game 2's events", b2n["includes_today"] is False, b2n)
check("...and the count holds games 1 and before (2)", b2n["home_runs"] == 2, b2n)

print("installed apps (no game_start)")
old = bat()
check("everything through the date, and includes_today true on any row that day (as before)",
      old["home_runs"] == 2 and old["includes_today"] is True, old)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
