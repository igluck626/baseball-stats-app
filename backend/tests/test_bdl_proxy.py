#!/usr/bin/env python3
"""The app's balldontlie pass-through (api/bdl_proxy.py, GET /bdl/mlb/v1/{endpoint}).

⚠️ THE CHECKS THAT MATTER:
  • only the seven endpoints the app uses are forwarded; anything else is a 404 and never reaches balldontlie
  • the query string goes through EXACTLY (repeated array params, their order, percent-encoding)
  • our key is added to the upstream request and never comes back to the caller
  • a shared answer is reused within its time, refetched after; error answers aren't kept
  • a caller over the per-minute cap gets 429 (the app retries those); other callers are unaffected
  • no key on the server → 503, not a request without one

No network (the upstream call is replaced), no database. Standalone, no pytest.
Run: <backend python> backend/tests/test_bdl_proxy.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"          # unreachable on purpose
os.environ["BDL_KEY"] = "server-key-for-tests"
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import bdl_proxy as bp  # noqa: E402


class Resp:
    def __init__(self, status=200, body=b'{"data":[]}'):
        self.status_code, self.content = status, body


calls = []


def fake_get(url, headers=None, timeout=None):
    calls.append((url, dict(headers or {})))
    return NEXT.pop(0) if NEXT else Resp()


NEXT = []
print("forwarding")
st, body = bp.fetch("stats", "game_ids%5B%5D=5058766&per_page=100", now=1000.0, get=fake_get)
check("an allowed endpoint is forwarded to balldontlie's MLB API",
      st == 200 and calls[-1][0] == "https://api.balldontlie.io/mlb/v1/stats?game_ids%5B%5D=5058766&per_page=100", calls[-1:])
check("with our key in the Authorization header", calls[-1][1].get("Authorization") == "server-key-for-tests")
st, _ = bp.fetch("season_stats", "player_ids[]=1&player_ids[]=2&season=2026", now=1000.0, get=fake_get)
check("repeated array params pass through exactly, in order",
      calls[-1][0].endswith("season_stats?player_ids[]=1&player_ids[]=2&season=2026"), calls[-1][0])
n = len(calls)
for ep in ("players", "teams", "player_injuries", "../nba/v1/games", "games/123"):
    st, _ = bp.fetch(ep, "", now=1000.0, get=fake_get)
    check(f"not on the list ({ep!r}) → 404, nothing sent", st == 404 and len(calls) == n, (st, len(calls)))

print("the shared answer")
NEXT[:] = [Resp(200, b'{"data":[1]}')]
st, body = bp.fetch("plays", "game_id=9", now=2000.0, get=fake_get)
n = len(calls)
st2, body2 = bp.fetch("plays", "game_id=9", now=2005.0, get=fake_get)
check("reused within its time (plays: 10 s), no second call", body2 == body and len(calls) == n)
NEXT[:] = [Resp(200, b'{"data":[2]}')]
st3, body3 = bp.fetch("plays", "game_id=9", now=2011.0, get=fake_get)
check("refetched after it", body3 == b'{"data":[2]}' and len(calls) == n + 1)
NEXT[:] = [Resp(429, b'{"error":"rate"}'), Resp(200, b'{"data":[3]}')]
st4, _ = bp.fetch("games", "dates[]=2026-09-20", now=3000.0, get=fake_get)
st5, b5 = bp.fetch("games", "dates[]=2026-09-20", now=3001.0, get=fake_get)
check("an upstream error passes through and isn't kept", st4 == 429 and st5 == 200 and b5 == b'{"data":[3]}', (st4, st5))

print("the cap per caller")
bp._hits.clear()
ok = [bp.allowed("1.2.3.4", now=5000.0 + i * 0.01) for i in range(bp.RATE_LIMIT)]
check(f"{bp.RATE_LIMIT} requests a minute are allowed", all(ok))
check("the next one isn't", bp.allowed("1.2.3.4", now=5004.0) is False)
check("another caller is unaffected", bp.allowed("5.6.7.8", now=5004.0) is True)
check("a minute later the first caller is allowed again", bp.allowed("1.2.3.4", now=5061.0) is True)

print("no key")
os.environ.pop("BDL_KEY")
n = len(calls)
st, _ = bp.fetch("stats", "game_ids[]=1", now=6000.0, get=fake_get)
check("no key on the server → 503, nothing sent", st == 503 and len(calls) == n, st)
os.environ["BDL_KEY"] = "server-key-for-tests"

print("the route")
import main  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
bp._hits.clear(); bp._cache.clear()
seen = []


def fake_get2(url, headers=None, timeout=None):
    seen.append(url)
    return Resp(200, b'{"data":[{"id":1}],"meta":{}}')


orig = bp.fetch
bp.fetch = lambda ep, q, now=None, get=None: orig(ep, q, now=now, get=fake_get2)
c = TestClient(main.app)
r = c.get("/bdl/mlb/v1/lineups?game_ids[]=5058766&per_page=100", headers={"x-forwarded-for": "9.9.9.9, 10.0.0.1"})
check("GET /bdl/mlb/v1/lineups answers with balldontlie's body", r.status_code == 200 and r.json()["data"][0]["id"] == 1, r.text)
check("...and no header carries the key back", "server-key-for-tests" not in str(r.headers) and "server-key-for-tests" not in r.text)
r = c.get("/bdl/mlb/v1/players?search=x")
check("an endpoint not on the list is a 404 from the route too", r.status_code == 404)
check("the caller is the first X-Forwarded-For address (Railway's proxy would otherwise make everyone one caller)",
      "9.9.9.9" in bp._hits and "10.0.0.1" not in bp._hits, list(bp._hits))
bp.fetch = orig

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
