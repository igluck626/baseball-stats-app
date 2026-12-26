"""Our own id numbers (data/own_player_ids.json) for players no source gives an MLB id.

  • every number is unique, 9,000,001 or higher, and belongs to a man in Lahman and in Retrosheet's biofile whose
    debut dates agree
  • the Lahman, game-log and season-file bridges and both reverse maps give each man the same number, and no two
    Lahman ids share one
  • a source that later gives one of them another number stops the loader

Standalone, no pytest.
"""
import csv
import os
import sys

os.environ["DATABASE_URL"] = "postgresql://none/none"
HERE = os.path.dirname(os.path.abspath(__file__))
B = os.path.dirname(HERE)
sys.path[:0] = [os.path.join(B, "scripts"), os.path.join(B, "api"), B]
import data_service  # noqa: E402
import lahman_load  # noqa: E402
import own_ids  # noqa: E402
import retrosheet_aggregate  # noqa: E402
import retrosheet_gamelogs  # noqa: E402

results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {name}" + ("" if ok else f"  ({detail})"))


def rows(*path):
    with open(os.path.join(B, "data", *path), newline="", encoding="utf-8-sig") as fh:
        return list(csv.DictReader(fh))


P = own_ids.players()
ids = [p["player_id"] for p in P]
check("28 men, each with his own number from 9,000,001 up", len(P) == 28 == len(set(ids)) and min(ids) == own_ids.FIRST)
people = {r["playerID"]: r for r in rows("lahman", "People.csv")}
bio = {r["PLAYERID"]: r for r in rows("retrosheet", "biofile.csv")}


def debuts(p):
    m, d, y = bio[p["retroID"]]["PLAY DEBUT"].split("/")
    return people[p["playerID"]]["debut"], f"{y}-{m}-{d}"


bad = [p["name"] for p in P if people[p["playerID"]]["bbrefID"] != p["bbrefID"] or people[p["playerID"]]["retroID"] != p["retroID"]
       or len(set(debuts(p))) != 1]
check("Lahman and Retrosheet agree on each man's ids and debut", not bad, bad)

lah = lahman_load._load_chadwick_bridge()
check("the season loader finds every one", all(lah.get(p["playerID"]) == p["player_id"] for p in P))
check("no two Lahman ids share a number", len(set(lah.values())) == len(lah))
for name, bridge in (("game-log", retrosheet_gamelogs._load_bridge()), ("season-file", retrosheet_aggregate._bridge())):
    check(f"the {name} loader finds every one", all(bridge.get(p["retroID"]) == p["player_id"] for p in P))
check("and back again", all(data_service._load_chadwick_mlbam_to_retro()[p["player_id"]] == p["retroID"]
                            and data_service._load_chadwick_mlbam_to_bbref()[p["player_id"]] == p["bbrefID"] for p in P))
check("Spencer (1872) has his MLB id", lah.get("spenc01") == 122576)
try:
    own_ids.add_to({P[0]["playerID"]: 123456}, "playerID")
    stopped = False
except SystemExit:
    stopped = True
check("a new MLB id for one of them stops the loader", stopped)
taylor = next(p["player_id"] for p in P if p["name"] == "Jack Taylor")
won = sum(int(r["W"]) for r in rows("retrosheet", "retrosheet_pitching_seasons.csv") if int(r["player_id"]) == taylor)
check("Jack Taylor's season files hold his 1898-1907 wins", 145 <= won <= 155, won)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
