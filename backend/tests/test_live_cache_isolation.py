#!/usr/bin/env python3
"""Live game state lives in its own store (api/live_service.py), not the endpoint-payload cache.

⚠️ THE CHECK THAT MATTERS: the nightly, the WAR / OPS+ writers and /admin/cache/clear call the payload cache's clear();
that must not empty /live/games or forget the slots and leaders already shown. It did: during day games the wipe blanked
live scores for ~50 s (the pre-release audit, 2026-12-01).

No database, no network. Standalone, no pytest. Run: <backend python> backend/tests/test_live_cache_isolation.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"          # unreachable on purpose
import main  # noqa: E402
import live_service  # noqa: E402

ok = []
live_service._cache.set(live_service._SUMMARY_KEY, {"count": 3, "games": [1, 2, 3]}, 60)
main._cache.set("standings:2026", {"x": 1}, 60)
main._cache.clear()                                    # what the nightly and the WAR / OPS+ writers do
ok.append(live_service._cache is not main._cache)
ok.append((live_service._cache.get(live_service._SUMMARY_KEY) or {}).get("count") == 3)
ok.append(main._cache.get("standings:2026") is None)
print("  [%s] the live store is separate from the payload cache" % ("PASS" if ok[0] else "FAIL"))
print("  [%s] clearing the payload cache leaves the live summary in place" % ("PASS" if ok[1] else "FAIL"))
print("  [%s] ...and still clears the payloads" % ("PASS" if ok[2] else "FAIL"))
print(f"\n{sum(ok)}/{len(ok)} passed")
sys.exit(0 if all(ok) else 1)
