#!/usr/bin/env python3
"""A pitcher on an MVP or rookie ballot opens on his pitching (2027-01-01).

⚠️ THE CHECKS THAT MATTER:
  • `is_pitcher` is True for a pitcher on any ballot: it was True only on the Cy Young's, so every pitcher on
    the other two opened on a hitter's page (0.0 WAR and dashes)
  • a hitter, a hitter who threw an inning, and a two-way player still open on batting
  • an NL pitcher's own at-bats don't make him a hitter; a Cy Young ballot is all pitchers

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_award_voting_role.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "scripts"), os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


try:
    import pgserver
except ImportError:
    print("  [FAIL] pgserver installed (pip install pgserver)")
    sys.exit(1)

srv = pgserver.get_server(tempfile.mkdtemp(prefix="award_role_"), cleanup_mode="stop")
os.environ["DATABASE_URL"] = srv.get_uri()
os.environ.pop("WAR_VERSION", None)

import data_service as ds  # noqa: E402
from database import connection  # noqa: E402
from database.models import Pitcher, PitcherSeason, Player, PlayerAwardShare, PlayerSeason  # noqa: E402

connection.init_db()
YEAR = 2014
# name: (PA, IP), None for no row on that side
MEN = {"Hitter": (650, None), "Pitcher": (None, 200.0), "NL Pitcher": (90, 198.0),
       "Two Way": (600, 130.0), "Mop Up": (500, 1.0), "No Season": (None, None)}
with connection.get_session() as db:
    for pid, (name, (pa, ip)) in enumerate(MEN.items(), 1):
        db.add(Player(player_id=pid, name=name, position="OF"))
        db.add(Pitcher(player_id=pid, name=name, position="P"))
        db.flush()
        if pa is not None:
            db.add(PlayerSeason(player_id=pid, year=YEAR, team="LAN", league="NL", G=150, PA=pa, AB=pa, H=20, HR=1))
        if ip is not None:
            db.add(PitcherSeason(player_id=pid, year=YEAR, team="LAN", league="NL", G=30, IP=ip, SO=100))
        for award in ("MVP", "ROY", "CY Young"):
            db.add(PlayerAwardShare(player_id=pid, year=YEAR, award_id=award, league="NL", points_won=100.0 - pid,
                                    points_max=420.0, votes_first=0, rank=pid))

for award in ("MVP", "ROY"):
    role = {e["player"]["name"]: e["player"]["is_pitcher"] for e in ds.get_award_voting(award, YEAR, "NL")["entries"]}
    for name, want in (("Pitcher", True), ("NL Pitcher", True), ("Hitter", False), ("Two Way", False),
                       ("Mop Up", False), ("No Season", False)):
        check(f"{award}: {name} opens on {'pitching' if want else 'batting'}", role.get(name) is want, role.get(name))
cy = [e["player"]["is_pitcher"] for e in ds.get_award_voting("CY Young", YEAR, "NL")["entries"]]
check("Cy Young: all pitchers", len(cy) == len(MEN) and all(v is True for v in cy), cy)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if results and all(results) else 1)
