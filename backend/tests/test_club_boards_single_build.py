#!/usr/bin/env python3
"""The traded seasons behind every team board are built once, not by each waiting request (api/club_boards.py).

Home asks for eight team boards at the same moment. When the ten-minute copy ran out, each of the eight rebuilt it,
and Home took nine seconds instead of one (live server, 2026-12-30).

Standalone, no pytest, no database. Run: <backend python> backend/tests/test_club_boards_single_build.py
"""
import contextlib
import os
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ.setdefault("DATABASE_URL", "postgresql://x@localhost/x")    # unreachable on purpose
import club_boards                                                 # noqa: E402

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


builds = []
gate = threading.Lock()
fail = False


def traded(db, role):
    with gate:
        builds.append(role)
        n = len(builds)
    time.sleep(0.2)
    if fail:
        raise RuntimeError("database away")
    return {"build": n}


@contextlib.contextmanager
def session():
    yield None


club_boards.season_teams.traded_seasons = traded
club_boards._season_rows = lambda db, role, keys: {}
club_boards.connection.get_session = session


def eight():
    started = time.time()
    with ThreadPoolExecutor(8) as pool:
        got = list(pool.map(lambda _: club_boards._traded_with_rows(None, "bat")[0]["build"], range(8)))
    return got, time.time() - started


def settle():
    """Until the background refresh has let go of the lock."""
    with club_boards._traded_locks["bat"]:
        pass


def expire():
    _, t, s = club_boards._traded_cache["bat"]
    club_boards._traded_cache["bat"] = (time.time() - club_boards._TRADED_TTL - 1, t, s)


print("no copy yet")
got, _ = eight()
check("eight requests, one build, one answer", got == [1] * 8 and builds == ["bat"], (got, builds))

print("a fresh copy")
eight()
check("is used as it is", builds == ["bat"], builds)

print("an old copy")
expire()
got, took = eight()
check("is served at once", got == [1] * 8 and took < 0.15, (got, took))
settle()
check("while one background build replaces it", builds == ["bat"] * 2, builds)
check("which the next request gets", club_boards._traded_with_rows(None, "bat")[0]["build"] == 2)

print("a refresh that fails")
expire()
fail = True
eight()
settle()
check("keeps the old copy", club_boards._traded_cache["bat"][1]["build"] == 2)
fail = False
club_boards._traded_with_rows(None, "bat")
settle()
check("and the next request tries again", club_boards._traded_cache["bat"][1]["build"] == 4, builds)

print("warm")
builds.clear()
club_boards.warm("test")
check("builds both roles", builds == ["bat", "pit"], builds)
check("and releases both locks", not any(lock.locked() for lock in club_boards._traded_locks.values()))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if results and all(results) else 1)
