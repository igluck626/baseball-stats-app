"""The app's balldontlie requests, passed through our server so the API key never ships in the app.

WHY. The iOS app used to call api.balldontlie.io itself with the paid key written into its code (the pre-release
audit, 2026-12-01): anyone with the app could pull the key out, and abuse would rate-limit or ban it — taking live
scores down for every user. Now the app asks us; we add the key and forward.

WHAT IT FORWARDS. Only the seven read endpoints the app uses (`ENDPOINTS`), GET only, the query string passed through
EXACTLY as the app sent it (balldontlie's array params repeat: `player_ids[]=1&player_ids[]=2`). Anything else → 404.

SHARED, SHORT CACHE. One answer per exact URL is kept for a few seconds (live feeds) to a minute (standings, season
lines), so many people on the same game cost balldontlie one call. Error answers aren't kept.

A CAP PER CALLER. A client address gets `RATE_LIMIT` requests a minute; beyond that, 429 (the app already retries a 429
after two seconds). It keeps the relay from being anyone's free balldontlie key.

THE KEY never leaves the server: it is added to the upstream request only, and no upstream header is passed back.
"""
from __future__ import annotations

import collections
import os
import threading
import time
from typing import Optional

import requests

UPSTREAM = "https://api.balldontlie.io/mlb/v1/"
# endpoint -> seconds an answer is kept
ENDPOINTS: dict[str, int] = {
    "games": 15,
    "stats": 10,
    "plays": 10,
    "plate_appearances": 10,
    "lineups": 120,
    "standings": 60,
    "season_stats": 60,
}
RATE_LIMIT = 600            # requests per caller per minute — high, because a phone carrier can put many users
                            # behind one address; one person live-following a game makes ~20-40 a minute
TIMEOUT_S = 20
MAX_CACHE = 3000

_lock = threading.Lock()
_cache: "collections.OrderedDict[str, tuple[float, bytes]]" = collections.OrderedDict()
_hits: dict[str, collections.deque] = {}


def _key() -> Optional[str]:
    return os.environ.get("BDL_KEY") or None


def allowed(caller: str, now: Optional[float] = None) -> bool:
    """True when `caller` is under RATE_LIMIT requests in the last 60 seconds (and counts this one)."""
    now = time.time() if now is None else now
    with _lock:
        q = _hits.setdefault(caller, collections.deque())
        while q and now - q[0] > 60:
            q.popleft()
        if len(q) >= RATE_LIMIT:
            return False
        q.append(now)
        if len(_hits) > 20000:                       # forget idle callers
            for k in [k for k, v in _hits.items() if not v or now - v[-1] > 60]:
                _hits.pop(k, None)
        return True


def fetch(endpoint: str, raw_query: str, now: Optional[float] = None,
          get=requests.get) -> tuple[int, bytes]:
    """(status, body) for GET /mlb/v1/{endpoint}?{raw_query}. 404 for an endpoint not on the list; 503 when the
    server has no key. `get` is replaceable for tests."""
    ttl = ENDPOINTS.get(endpoint)
    if ttl is None:
        return 404, b'{"detail":"Not Found"}'
    key = _key()
    if not key:
        return 503, b'{"detail":"live data is unavailable right now"}'
    url = UPSTREAM + endpoint + (("?" + raw_query) if raw_query else "")
    now = time.time() if now is None else now
    with _lock:
        hit = _cache.get(url)
        if hit and now - hit[0] < ttl:
            _cache.move_to_end(url)
            return 200, hit[1]
    try:
        resp = get(url, headers={"Authorization": key, "Accept": "application/json"}, timeout=TIMEOUT_S)
    except requests.RequestException:
        return 502, b'{"detail":"live data is unavailable right now"}'
    body = resp.content
    if resp.status_code == 200:
        with _lock:
            _cache[url] = (now, body)
            _cache.move_to_end(url)
            while len(_cache) > MAX_CACHE:
                _cache.popitem(last=False)
    return resp.status_code, body
