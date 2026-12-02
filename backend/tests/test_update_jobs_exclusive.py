#!/usr/bin/env python3
"""The nightly and the catch-up never run at once (the pre-release audit, 2026-12-01).

⚠️ THE CHECKS THAT MATTER:
  • a catch-up asked for while a nightly runs steps aside (not an error: the cron isn't failed)
  • a stale nightly flag (a killed worker) doesn't block the catch-up forever
  • a nightly asked for while a catch-up runs is still accepted, and its worker waits for the catch-up
    to finish before it touches anything (a day's nightly is never skipped)
  • both claims happen under one shared lock, so two near-simultaneous requests can't both get through

Calls the endpoint functions directly; the worker threads are replaced. No database, no network.
Standalone, no pytest. Run: <backend python> backend/tests/test_update_jobs_exclusive.py
"""
import datetime
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"          # unreachable on purpose
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import main  # noqa: E402

started = []
main._run_catchup_update = lambda: started.append("catchup")
main._run_nightly_update = lambda: started.append("nightly")


def iso(minutes_ago):
    return (datetime.datetime.utcnow() - datetime.timedelta(minutes=minutes_ago)).isoformat() + "Z"


def reset():
    started.clear()
    main._nightly_state.update(running=False, last_started=None, error=None)
    main._catchup_state.update(running=False, last_started=None, error=None)


print("the catch-up steps aside for a nightly")
reset()
main._nightly_state.update(running=True, last_started=iso(20))
r = main.start_catchup_update()
check("a catch-up during a nightly is skipped, with a plain reason",
      r["status"] == "skipped_nightly_running" and not main._catchup_state["running"], r)
import time; time.sleep(0.1)
check("...and no catch-up worker started", "catchup" not in started, started)

reset()
main._nightly_state.update(running=True, last_started=iso(4 * 60))
r = main.start_catchup_update()
time.sleep(0.1)
check("a nightly flag older than 3 hours (a killed worker) doesn't block it", r["status"] == "started" and "catchup" in started, r)

reset()
r = main.start_catchup_update()
time.sleep(0.1)
check("with nothing running, the catch-up starts as before", r["status"] == "started" and "catchup" in started, r)

print("the nightly waits out a catch-up")
reset()
main._catchup_state.update(running=True, last_started=iso(1))
r = main.start_nightly_update()
time.sleep(0.1)
check("a nightly during a catch-up is still accepted (never skipped)", r["status"] == "started" and "nightly" in started, r)
check("a fresh catch-up counts as running", main._catchup_running_fresh() is True)
main._catchup_state.update(running=True, last_started=iso(45))
check("a catch-up flag older than 30 minutes doesn't (the nightly won't wait on a dead worker)",
      main._catchup_running_fresh() is False)
main._catchup_state.update(running=False)
check("no catch-up: nothing to wait for", main._catchup_running_fresh() is False)

src = open(os.path.join(HERE, "..", "api", "main.py")).read()
body = src[src.index("def _run_nightly_update"):src.index("def _run_catchup_update")]
check("the nightly worker's wait comes before it resets its state or reads anything",
      body.index("_catchup_running_fresh()") < body.index("_nightly_state.update(") < body.index("data_service._current_year()"))
check("...and the wait is capped (35 min, past the catch-up's 30-min stale mark)",
      main._NIGHTLY_WAITS_FOR_CATCHUP > main._CATCHUP_STALE_AFTER)

print("one lock for both claims")
n = src[src.index("def start_nightly_update"):src.index("def reset_nightly_update")]
c = src[src.index("def start_catchup_update"):src.index("def _claim_catchup")]
check("the nightly claims under the shared lock", "with _update_jobs_lock, _nightly_lock:" in n)
check("the catch-up checks the nightly and claims under the same lock",
      "with _update_jobs_lock:" in c and c.index("with _update_jobs_lock:") < c.index("_nightly_state[\"running\"]")
      < c.index("return _claim_catchup()"))

reset()
print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
