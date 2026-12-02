#!/usr/bin/env python3
"""The nightly reports what failed instead of reading it as "nothing there" (the pre-release audit, 2026-12-01).

⚠️ THE CHECKS THAT MATTER:
  • a balldontlie 429 / 5xx / dropped connection is retried (honouring Retry-After) before it fails; a 404 or other
    4xx is an answer and is raised at once
  • a failed /games request for a date RAISES — it used to come back as [] and the date read "0 games, ok"
  • the game-log phase counts the dates that failed (the summary's failure counts were hard-coded 0)
  • a failed standings fetch raises instead of reporting "0 updated, 0 failed"
  • the nightly turns a recent failed date, or too many failed players, into an incomplete run (which keeps WAR and
    OPS+ from recomputing on short data), and lists what it survived as `problems`

No database, no network (urlopen and the per-date saver are replaced). Standalone, no pytest.
Run: <backend python> backend/tests/test_nightly_failures_reported.py
"""
import datetime
import email.message
import io
import os
import sys
import urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"          # unreachable on purpose
os.environ["BDL_KEY"] = "test"
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import data_service as ds  # noqa: E402
import nightly_update as nu  # noqa: E402

sleeps = []
ds.time.sleep = lambda s: sleeps.append(s)


def http_error(code, retry_after=None):
    h = email.message.Message()
    if retry_after:
        h["Retry-After"] = retry_after
    return urllib.error.HTTPError("https://x", code, "err", h, io.BytesIO(b""))


class Resp:
    def __init__(self, body=b'{"data": [1]}'):
        self.body = body

    def read(self):
        return self.body

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def urlopen_sequence(seq):
    calls = []

    def fake(req, timeout=None):
        calls.append(req.full_url)
        item = seq[min(len(calls) - 1, len(seq) - 1)]
        if isinstance(item, Exception):
            raise item
        return item
    return fake, calls


print("retries")
fake, calls = urlopen_sequence([http_error(429, "3"), Resp()])
ds.urllib.request.urlopen = fake
sleeps.clear()
check("a 429 is retried, waiting what Retry-After says (3 s)", ds._bdl_get_json("games") == {"data": [1]} and sleeps == [3.0], (sleeps, calls))
fake, calls = urlopen_sequence([http_error(503), urllib.error.URLError("reset"), Resp()])
ds.urllib.request.urlopen = fake
sleeps.clear()
check("a 5xx then a dropped connection: two retries (2 s, 6 s), then the answer",
      ds._bdl_get_json("stats") == {"data": [1]} and sleeps == [2.0, 6.0] and len(calls) == 3, (sleeps, calls))
fake, calls = urlopen_sequence([http_error(503)])
ds.urllib.request.urlopen = fake
try:
    ds._bdl_get_json("stats")
    check("three failures in a row raise", False, "returned")
except urllib.error.HTTPError as e:
    check("three failures in a row raise (after three tries)", e.code == 503 and len(calls) == 3, len(calls))
fake, calls = urlopen_sequence([http_error(404)])
ds.urllib.request.urlopen = fake
try:
    ds._bdl_get_json("players/1")
    check("a 404 raises at once", False, "returned")
except urllib.error.HTTPError:
    check("a 404 is an answer: raised at once, no retry", len(calls) == 1, len(calls))

print("a failed date")
ds._bdl_get_json = lambda path, params=None: (_ for _ in ()).throw(RuntimeError("429 after retries"))
try:
    ds.fetch_bdl_games_for_date("2026-09-20")
    check("a failed /games request raises (not [] = '0 games')", False, "returned")
except RuntimeError:
    check("a failed /games request raises (not [] = '0 games')", True)

print("the game-log phase counts failed dates")
today = datetime.date.today()
bad = {(today - datetime.timedelta(days=1)).isoformat(), (today - datetime.timedelta(days=20)).isoformat()}


def fake_save(date_str):
    if date_str in bad:
        raise RuntimeError("boom")
    return {"status": "ok", "games": 1, "bat_rows": 18, "pit_rows": 6, "skipped_unmapped_players": 0}


nu.data_service.save_bdl_gamelogs_for_date = fake_save
nu._ids_with_current_season = lambda model, year: set()
gl = nu._update_gamelogs(today.year)
check("dates_failed = 2 and both are named", gl["dates_failed"] == 2 and set(gl["failed_dates"]) == bad, gl)
check("the old key carries the count too (was hard-coded 0)", gl["batters_failed"] == 2, gl["batters_failed"])

print("standings")
nu._build_team_meta_by_id = lambda: {"1": ("NYA", "NYY")}
nu.data_service._bdl_get_json = lambda path, params=None: (_ for _ in ()).throw(RuntimeError("down"))
try:
    nu._update_standings(today.year)
    check("a failed standings fetch raises (not '0 updated, 0 failed')", False, "returned")
except RuntimeError:
    check("a failed standings fetch raises (not '0 updated, 0 failed')", True)

print("the nightly marks an incomplete run")
src = open(os.path.join(HERE, "..", "api", "main.py")).read()
body = src[src.index("def _run_nightly_update"):src.index("def _run_catchup_update")]
check("a failed recent date (last 3 days) is 'incomplete'; an older one only a problem",
      "range(3)" in body and "incomplete.append(f\"game logs failed for" in body and "problems.append(f\"game logs failed for older" in body)
check("too many failed players (> max(25, 5%)) is 'incomplete'", "failed > max(25, 0.05 * total)" in body)
check("an incomplete run sets the nightly error (which WAR / OPS+ are gated on) and lists problems",
      '_nightly_state["error"] = "incomplete: "' in body and '_nightly_state["problems"] = problems + incomplete' in body
      and '_start_war_nightly("nightly", _nightly_state.get("error"))' in body)
check("a failed standings fetch is a problem, and the run goes on to the game logs",
      'problems.append(f"standings fetch failed' in body and body.index("standings fetch failed") < body.index("starting gamelogs phase"))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
