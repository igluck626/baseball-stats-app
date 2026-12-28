#!/usr/bin/env python3
"""Are the nightly WAR and OPS+/ERA+ steps, and the new season's standings, all right?

Run by .github/workflows/war-nightly-freshness.yml and standings-freshness.yml on the public status answers.
Standard library only (the workflows install nothing). The rules are plain functions so
tests/test_check_nightly.py can put them on any date.

    check_nightly.py war  war.json
    check_nightly.py plus plus.json --window war.json
    check_nightly.py no-standings phase.json          # standings answered 404 for this year
"""
import datetime as dt
import json
import sys

MAX_AGE_HOURS = 26        # one missed nightly plus the catch-up's slack
MAX_INPUT_DAYS = 5        # the All-Star break leaves up to four days without a regular-season game
WARN_DAYS = 3             # say a step is still in practice mode this long before Opening Day


def _day(now):
    return (now - dt.timedelta(hours=5)).date()          # near enough to Eastern for a day test


def _window(war):
    w = ((war.get("last") or {}).get("window")) or [None, None]
    return tuple(dt.date.fromisoformat(x) if x else None for x in w)


def _age_hours(last, now):
    fin = dt.datetime.fromisoformat(last["finished"].replace("Z", "+00:00"))
    return (now - (fin if fin.tzinfo else fin.replace(tzinfo=dt.timezone.utc))).total_seconds() / 3600


def _mode(status, name, window, today):
    """Practice mode (or off) is fine in the offseason. In the season it isn't: nothing is saved, so career
    figures go blank for every man who has played."""
    lo, hi = window
    due = (lo - dt.timedelta(days=WARN_DAYS) <= today <= hi) if lo and hi else 4 <= today.month <= 9
    if due and status.get("mode") != "write":
        return [f"{name} is in {status.get('mode')} mode in season: nothing is saved and careers go blank. "
                f"Set {name}_NIGHTLY=write"]
    return []


def war_problems(status, now):
    last, today, window = status.get("last") or {}, _day(now), _window(status)
    problems = _mode(status, "WAR", window, today)
    if status.get("mode") == "off":
        return problems
    if not last:
        return problems + ["no run has been reported"]
    if last.get("status") in ("refused", "error"):
        problems.append(f"last run {last['status']}: {last.get('refusals') or last.get('error')}")
    lo, hi = window
    if 4 <= today.month <= 9 and not (lo and hi):
        # mid-season with no season dates: the games list came back empty or cut short
        problems.append(f"no season window in {today:%B} (last run {last.get('status')})")
    if lo and hi and lo <= today <= hi + dt.timedelta(days=3):
        age = _age_hours(last, now)
        if age > MAX_AGE_HOURS:
            problems.append(f"last run finished {age:.1f}h ago")
        # from the day after Opening Day: on Opening Day itself the 15:00 UTC run comes before its games
        thru = last.get("inputs_through")
        if today > lo and (not thru or (today - dt.date.fromisoformat(thru)).days > MAX_INPUT_DAYS):
            problems.append(f"newest game counted is {thru}")
    return problems


def plus_problems(status, window, now):
    """The OPS+/ERA+ step runs after every nightly, all year, so its age counts all year."""
    last = status.get("last") or {}
    problems = _mode(status, "PLUS", window, _day(now))
    if status.get("mode") == "off":
        return problems
    if not last:
        return problems + ["no run has been reported"]
    if last.get("status") in ("refused", "error"):
        problems.append(f"last run {last['status']}: {last.get('refusals') or last.get('error')}")
    age = _age_hours(last, now)
    if age > MAX_AGE_HOURS:
        problems.append(f"last run finished {age:.1f}h ago")
    return problems


def no_standings_problems(phase, now):
    """This year has no standings. Right from Jan 1 until the season starts; wrong once Opening Day has passed,
    or in April and later when no Opening Day is known (a delayed season says so with a later date)."""
    today = _day(now)
    opening = (phase or {}).get("opening_day")
    if opening:
        late = today > dt.date.fromisoformat(opening) + dt.timedelta(days=1)
        return [f"no {now:%Y} standings, and Opening Day was {opening}"] if late else []
    return [f"no {now:%Y} standings in {today:%B}, and no Opening Day is known"] if today.month >= 4 else []


def main(argv):
    now = dt.datetime.now(dt.timezone.utc)
    kind, status = argv[0], json.load(open(argv[1]))
    if kind == "war":
        problems = war_problems(status, now)
    elif kind == "plus":
        problems = plus_problems(status, _window(json.load(open(argv[argv.index("--window") + 1]))), now)
    elif kind == "no-standings":
        problems = no_standings_problems(status, now)
    else:
        raise SystemExit(f"unknown check {kind}")
    last = status.get("last") or {}
    print(f"{kind}: mode={status.get('mode')} last={last.get('status')} finished={last.get('finished')} "
          f"inputs_through={last.get('inputs_through')} -> {'; '.join(problems) or 'ok'}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
