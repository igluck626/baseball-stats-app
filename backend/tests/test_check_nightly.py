#!/usr/bin/env python3
"""The monitors' rules (scripts/check_nightly.py), on dates through 2027. Run: python3 backend/tests/test_check_nightly.py"""
import datetime as dt
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts"))
import check_nightly as cn  # noqa: E402

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


def at(s):
    return dt.datetime.fromisoformat(s + "T17:00:00+00:00")


def st(mode, day, status="written", window=("2027-03-25", "2027-09-26"), thru=None, hours=2, **kw):
    fin = at(day) - dt.timedelta(hours=hours)
    return {"mode": mode, "last": {"status": status, "finished": fin.isoformat(), "window": list(window) if window else None,
                                   "inputs_through": thru, **kw}}


W = (dt.date(2027, 3, 25), dt.date(2027, 9, 26))
war = lambda s, d: cn.war_problems(s, at(d))
check("today's real state: practice mode in the offseason is fine", war(st("dry_run", "2026-12-28", "offseason", None), "2026-12-28") == [])
check("...and off too", war({"mode": "off", "last": None}, "2027-01-10") == [])
check("practice mode in early March, outside the season, is fine", war(st("dry_run", "2027-03-10", "outside_season"), "2027-03-10") == [])
check("three days before Opening Day it isn't", "write" in str(war(st("dry_run", "2027-03-22", "outside_season"), "2027-03-22")))
check("...nor in May, though the run itself is healthy", len(war(st("dry_run", "2027-05-10", "dry_run", thru="2027-05-09"), "2027-05-10")) == 1)
check("off in May fails", len(war({"mode": "off", "last": None}, "2027-05-10")) == 1)
check("writing in May is fine", war(st("write", "2027-05-10", thru="2027-05-09"), "2027-05-10") == [])
check("Opening Day itself, before its games", war(st("write", "2027-03-25", "no_games_yet"), "2027-03-25") == [])
check("a stopped run in season fails", "ago" in str(war(st("write", "2027-05-10", thru="2027-05-09", hours=30), "2027-05-10")))
check("old input fails; the All-Star break doesn't", "newest" in str(war(st("write", "2027-06-10", thru="2027-06-01"), "2027-06-10"))
      and war(st("write", "2027-07-15", thru="2027-07-11"), "2027-07-15") == [])
check("a refused run fails in any month", "refused" in str(war(st("write", "2027-01-10", "refused", None, refusals=["x"]), "2027-01-10")))
check("April with no season window fails", "window" in str(war(st("write", "2027-04-10", "outside_season", None), "2027-04-10")))
check("October after the season is fine", war(st("dry_run", "2027-10-20", "outside_season"), "2027-10-20") == [])

plus = lambda s, d, w=W: cn.plus_problems(s, w, at(d))
check("OPS+/ERA+ practice mode in winter is fine", plus(st("dry_run", "2026-12-28", "dry_run"), "2026-12-28", (None, None)) == [])
check("...in season it fails", len(plus(st("dry_run", "2027-05-10", "dry_run"), "2027-05-10")) == 1)
check("...a stopped step fails in winter too", "ago" in str(plus(st("dry_run", "2027-01-10", "dry_run", hours=30), "2027-01-10", (None, None))))
check("...refused fails, unchanged is fine", len(plus(st("write", "2027-05-10", "refused"), "2027-05-10")) == 1
      and plus(st("write", "2027-05-10", "unchanged"), "2027-05-10") == [])

ns = lambda o, d: cn.no_standings_problems({"opening_day": o}, at(d))
check("no 2027 standings in January, and on Opening Day, is right", ns(None, "2027-01-02") == [] and ns("2027-03-25", "2027-03-25") == [])
check("...two days after Opening Day it isn't", len(ns("2027-03-25", "2027-03-27")) == 1)
check("...in April with no known Opening Day it isn't; a season delayed to May is", len(ns(None, "2027-04-02")) == 1 and ns("2027-05-01", "2027-04-10") == [])

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
