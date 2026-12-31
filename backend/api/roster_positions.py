"""Where an active hitter plays now, from the active rosters.

`players.position` is his most-played position over a career, computed from
Lahman's fielding table, so it lags a man who moved: Bryce Harper "OF" in his
second year at first base, Mookie Betts "OF" while playing shortstop. Measured
2026-12-31 against Retrosheet's 2026 fielding, for the 482 roster hitters with
20 games: the stored position was right for 363, the roster's for 463.

So the API shows the roster's position for a hitter on an active roster, and
the stored one for everyone else (retired players, free agents). Display only:
the column is not written, and nothing that DECIDES by position — is this
batter row a pitcher's? does this balldontlie row match ours? — reads this.
Pitchers keep "P": the /ask code and the phantom-row checks compare with it.

⚠️ NEVER FETCHED ON THE REQUEST PATH. The whole list (about 13 pages) is read
in the background at boot and after the nightly; until it lands, and whenever
it can't be read, the last good list or the stored position is what shows.
"""
from __future__ import annotations

import logging
import threading
import time
from typing import Callable, Optional

log = logging.getLogger(__name__)

# balldontlie ships both vocabularies (see PositionAbbreviation in the app).
# Anything not listed — pitchers above all — leaves the stored position alone.
_SHORT = {
    "c": "C", "catcher": "C",
    "1b": "1B", "first base": "1B", "first baseman": "1B",
    "2b": "2B", "second base": "2B", "second baseman": "2B",
    "3b": "3B", "third base": "3B", "third baseman": "3B",
    "ss": "SS", "shortstop": "SS",
    "lf": "LF", "left field": "LF", "left fielder": "LF",
    "cf": "CF", "center field": "CF", "center fielder": "CF",
    "rf": "RF", "right field": "RF", "right fielder": "RF",
    "of": "OF", "outfield": "OF", "outfielder": "OF",
    "dh": "DH", "designated hitter": "DH",
}
_PITCHER_CODES = {"P", "SP", "RP", "CL", "CP", "RHP", "LHP"}
_OUTFIELD = {"LF", "CF", "RF"}
# Thirty 26-man rosters are 780 men; a list much shorter than that is a partial answer.
_MIN_PLAYERS = 600

_positions: dict[int, str] = {}


def short(position: Optional[str]) -> Optional[str]:
    """A hitter's position in the short form, None for a pitcher or a value we don't know."""
    return _SHORT.get((position or "").strip().lower())


def current(bdl_id: Optional[int], stored: Optional[str]) -> Optional[str]:
    """The position to show on a BATTER row: the roster's when he is on one."""
    if bdl_id is None or (stored or "").strip().upper() in _PITCHER_CODES:
        return stored
    roster = _positions.get(int(bdl_id))
    # A bare "OF" says less than the corner we may already hold.
    if roster is None or (roster == "OF" and stored in _OUTFIELD):
        return stored
    return roster


def refresh(fetch: Callable[[str, dict], dict]) -> bool:
    """Read every active roster and swap the list in whole. A failed or partial
    read raises or returns False, and the last good list stays."""
    global _positions
    found: dict[int, str] = {}
    seen: set[int] = set()
    cursor = None
    for _ in range(40):
        params: dict = {"per_page": 100}
        if cursor is not None:
            params["cursor"] = cursor
        page = fetch("players/active", params)
        for p in page.get("data") or []:
            if p.get("id") is None:
                continue
            seen.add(int(p["id"]))
            pos = short(p.get("position"))
            if pos:
                found[int(p["id"])] = pos
        cursor = (page.get("meta") or {}).get("next_cursor")
        if not cursor:
            break
        time.sleep(0.1)
    if cursor or len(seen) < _MIN_PLAYERS:
        log.warning("roster positions: only %d players read — keeping the last list", len(seen))
        return False
    _positions = found
    log.info("roster positions: %d hitters of %d players", len(found), len(seen))
    return True


def start_refresh(reason: str, fetch: Callable[[str, dict], dict], done: Callable[[], None],
                  retries: int = 4, retry_seconds: int = 900) -> threading.Thread:
    """Refresh in a daemon thread, retrying a failure. `done` runs after a good
    read — the caller drops responses cached with the old positions."""
    def _run():
        for attempt in range(retries + 1):
            try:
                if refresh(fetch):
                    done()
                    return
            except Exception as exc:  # noqa: BLE001
                log.warning("roster positions (%s): %s", reason, exc)
            if attempt < retries:
                time.sleep(retry_seconds)
        log.error("roster positions (%s): gave up; showing the last list or the stored positions", reason)
    t = threading.Thread(target=_run, name=f"roster-positions-{reason}", daemon=True)
    t.start()
    return t
