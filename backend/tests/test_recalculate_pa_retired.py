#!/usr/bin/env python3
"""POST /admin/recalculate-pa is retired (2026-12-24): it always answers 410 and never touches the database.

It used to set a past season's PA to a game-log sum without sacrifice bunts, and 0 for players whose logs we don't
hold: one call would have undone the official plate appearances written 2026-12-24.

Standalone, no pytest. Run: <backend python> backend/tests/test_recalculate_pa_retired.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"    # unreachable on purpose
os.environ["ADMIN_TOKEN"] = "test-only"
import main                                                  # noqa: E402
from fastapi.testclient import TestClient                    # noqa: E402

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


def no_db(*_a, **_k):
    raise AssertionError("the retired route opened a database session")


main.connection.get_session = no_db
client = TestClient(main.app)                                # no context manager: startup jobs don't run
for q in ("", "?season=1944", "?season=2025"):
    r = client.post("/admin/recalculate-pa" + q, headers={"X-Admin-Token": "test-only", "Authorization": "Bearer test-only"})
    check(f"{q or 'no season'}: refused with 410, no database", r.status_code == 410 and "retired" in r.text, (r.status_code, r.text[:120]))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
