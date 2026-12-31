#!/usr/bin/env python3
"""`roster_positions` — an active hitter shows his team's roster position.

⚠️ THE CHECKS THAT MATTER:
  • Only what is SHOWN changes: the row keeps its stored position, which the
    phantom-row check and the player matching read.
  • Pitchers keep the stored value ("P"), and a batter row marked "P" is never
    given a hitter's position.
  • A failed or partial read keeps the last good list; nobody on no roster
    changes.

Standalone, no pytest. Run: <backend python> backend/tests/test_roster_positions.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
import data_service as ds                                         # noqa: E402
import roster_positions as rp                                     # noqa: E402
from database.models import Pitcher, Player                       # noqa: E402

rp.time.sleep = lambda s: None
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


def pages(players, size=100, fail_at=None):
    """A stand-in for balldontlie's paged list; records the paths asked for."""
    calls = []

    def fetch(path, params):
        start = params.get("cursor", 0)
        calls.append((path, start))
        if fail_at is not None and len(calls) == fail_at:
            raise OSError("down")
        end = start + size
        return {"data": players[start:end], "meta": {"next_cursor": end if end < len(players) else None}}
    fetch.calls = calls
    return fetch


STARS = [{"id": 1, "position": "1B"}, {"id": 2, "position": "Shortstop"}, {"id": 3, "position": "SP"},
         {"id": 4, "position": "OF"}, {"id": 5, "position": "Relief Pitcher"}, {"id": 6, "position": "Utility"},
         {"id": 7, "position": "DH"}]
LEAGUE = STARS + [{"id": i, "position": "RP"} for i in range(100, 800)]

print("before any list")
check("the stored position shows", rp.current(1, "OF") == "OF")

print("a full list")
f = pages(LEAGUE)
check("every page is read", rp.refresh(f) and len(f.calls) == 8 and {p for p, _ in f.calls} == {"players/active"}, f.calls)
check("a man who moved shows where he plays (OF -> 1B)", rp.current(1, "OF") == "1B")
check("spelled-out positions are shortened", rp.current(2, "OF") == "SS")
check("a designated hitter", rp.current(7, "OF") == "DH")
check("a pitcher on the roster leaves the stored value", rp.current(3, "OF") == "OF" and rp.current(5, "1B") == "1B")
check("a batter row marked P stays P", rp.current(1, "P") == "P" and rp.current(1, "SP") == "SP")
check("OF never replaces a known corner", rp.current(4, "LF") == "LF" and rp.current(4, "2B") == "OF")
check("an unknown word is ignored", rp.current(6, "2B") == "2B")
check("a man on no roster keeps his", rp.current(99999, "3B") == "3B" and rp.current(None, "C") == "C")
check("a blank position is filled", rp.current(1, None) == "1B")

print("what the API sends")
row = Player(player_id=547180, name="Bryce Harper", position="OF", bdl_id=1)
check("a batter's bio carries the roster position", ds._bio_dict(row)["position"] == "1B")
check("the row itself is untouched", row.position == "OF")
check("a pitcher's bio keeps P", ds._bio_dict(Pitcher(player_id=9, name="A", position="P", bdl_id=1))["position"] == "P")

print("a bad read")
check("a short list is refused", rp.refresh(pages(LEAGUE[:300])) is False and rp.current(1, "OF") == "1B")
try:
    rp.refresh(pages([{"id": i, "position": "C"} for i in range(900)], fail_at=3))
    raised = False
except OSError:
    raised = True
check("a failed page keeps the last list", raised and rp.current(1, "OF") == "1B")

print("in the background")
done = []
tries = {"n": 0}


def flaky(path, params):
    tries["n"] += 1
    if tries["n"] == 1:
        raise OSError("down")
    return pages([{**p, "position": "3B"} if p["id"] == 1 else p for p in LEAGUE], size=1000)(path, params)


t = rp.start_refresh("test", flaky, lambda: done.append(1), retries=2, retry_seconds=0)
t.join(10)
check("a failure is retried, and the caller told once", done == [1] and rp.current(1, "OF") == "3B", (done, tries))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
