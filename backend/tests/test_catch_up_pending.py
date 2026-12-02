#!/usr/bin/env python3
"""The newly-mapped-player catch-up survives a failure (the pre-release audit, 2026-12-01).

⚠️ THE CHECKS THAT MATTER:
  • one player's failed request no longer ends the catch-up for every player after him
  • a failed player goes on a pending list (on the persistent volume) and is retried the next night;
    he used to be lost for good, because a mapped player is never passed in again
  • the list is written BEFORE the run, so a crash or redeploy mid-run loses nobody
  • a player who succeeds leaves the list; one who fails 14 nights running is dropped, loudly
  • the nightly passes tonight's mapped players through the list and reports failures as problems

No database, no network (the per-player step is replaced). Standalone, no pytest.
Run: <backend python> backend/tests/test_catch_up_pending.py
"""
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ.pop("DATABASE_URL", None)
import data_service as ds                                           # noqa: E402

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


class _Conn:
    @staticmethod
    def db_available():
        return True

    class _Ctx:
        def __enter__(self):
            return None

        def __exit__(self, *a):
            return False

    @classmethod
    def get_session(cls):
        return cls._Ctx()


ds.connection = _Conn
ds._gamelog_bdl_map = lambda db: {}
failing: set = set()
seen: list = []
file_at_start: list = []
PATH = os.path.join(tempfile.mkdtemp(), "catchup", "pending.json")


def fake_one(bdl_id, mlbam, full, season, out):
    if not seen:
        file_at_start.append(ds.catchup_pending_load(PATH))
    seen.append((bdl_id, mlbam))
    if (bdl_id, mlbam) in failing:
        raise RuntimeError("429 after retries")
    out["lines"] += 1


ds._catch_up_one = fake_one

print("one failure doesn't stop the rest")
failing = {(2, 20)}
out = ds.run_catch_up_with_pending([(1, 10), (2, 20), (3, 30)], 2026, PATH)
check("all three players were tried (the one after the failure too)", seen == [(1, 10), (2, 20), (3, 30)], seen)
check("two done, one failed", out["done"] == [(1, 10), (3, 30)] and out["failed"] == [(2, 20)], out)
check("the list was on disk, with all three, before the first player ran",
      file_at_start and file_at_start[0] == {"1:10": 0, "2:20": 0, "3:30": 0}, file_at_start)
check("afterwards the list holds only the failure, with one try counted",
      ds.catchup_pending_load(PATH) == {"2:20": 1} and out["pending_after"] == 1, ds.catchup_pending_load(PATH))

print("the next night")
seen.clear(); file_at_start.clear()
failing = set()
out = ds.run_catch_up_with_pending([(4, 40)], 2026, PATH)
check("last night's failure is retried alongside tonight's new player", sorted(seen) == [(2, 20), (4, 40)], seen)
check("both succeed: the list is empty", ds.catchup_pending_load(PATH) == {} and out["pending_after"] == 0)

print("giving up")
failing = {(5, 50)}
with open(PATH, "w") as f:
    json.dump({"5:50": ds.CATCHUP_MAX_TRIES - 2}, f)
ds.run_catch_up_with_pending([], 2026, PATH)
check("13 failed nights: still on the list", ds.catchup_pending_load(PATH) == {"5:50": ds.CATCHUP_MAX_TRIES - 1})
ds.run_catch_up_with_pending([], 2026, PATH)
check("the 14th failure drops him", ds.catchup_pending_load(PATH) == {} and ds.CATCHUP_MAX_TRIES == 14)

print("the file")
with open(PATH, "w") as f:
    f.write("not json")
check("an unreadable list reads as empty (no crash)", ds.catchup_pending_load(PATH) == {})
check("an unwritable volume is reported, not raised", ds.catchup_pending_save("/proc/nope/x.json", {"1:1": 0}) is False)
seen.clear()
failing = set()
out = ds.run_catch_up_with_pending([(6, 60)], 2026, "/proc/nope/x.json")
check("...and tonight's players still get their catch-up", seen == [(6, 60)] and out["done"] == [(6, 60)], seen)

print("the nightly")
src = open(os.path.join(HERE, "..", "api", "main.py")).read()
body = src[src.index("def _run_nightly_update"):src.index("def _run_catchup_update")]
check("the nightly runs the catch-up through the pending list on the volume",
      "run_catch_up_with_pending(" in body and "/data/catchup/pending.json" in body
      and "catch_up_player_gamelogs(" not in body)
check("failed players and a failed phase are reported as problems",
      "problems.append(f\"catch-up failed for" in body and "problems.append(f\"catch-up phase failed" in body)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
