"""Players no source gives an MLB id: our own numbers, from data/own_player_ids.json.

Every map from a Lahman, Baseball-Reference or Retrosheet id to our player_id takes them from here, so a
reload finds the same man under the same number.
"""
import json
import os

FIRST = 9_000_001
_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "data", "own_player_ids.json")


def players() -> list[dict]:
    """[{player_id, playerID (Lahman), bbrefID, retroID, name, years}]"""
    with open(_PATH, encoding="utf-8") as fh:
        return json.load(fh)["players"]


def add_to(bridge: dict, key: str) -> dict:
    """`bridge` ({outside id: player_id}) with our own numbers added; `key` is "playerID" or "retroID".
    A different number already there means a source now has the man's MLB id: stop, so he is moved to it by
    hand and never stored twice."""
    for p in players():
        have = bridge.get(p[key])
        if have is not None and have != p["player_id"]:
            raise SystemExit(f"own id {p['player_id']} ({p['name']}, {p[key]}): a source now gives {have}")
        bridge[p[key]] = p["player_id"]
    return bridge
