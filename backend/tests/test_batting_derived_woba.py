#!/usr/bin/env python3
"""wOBA from the historical loaders (scripts/lahman_load.py `_batting_derived`, which
scripts/retrosheet_ingest.py and the Lahman repair route reuse).

⚠️ THE CHECK THAT MATTERS (found 2026-12-02): the helper credited EVERY walk
(intentional ones too) and EVERY hit at the walk / single weights, on top of the
extra-base weights — Aaron Judge's 2024 came out .626 instead of .482. wOBA's
standard weights count unintentional walks (BB - IBB) and SINGLES, as the server's
own formulas (data_service: the current-season recalculation and career wOBA)
always have. The helper must agree with them to the third decimal.

Counts: Judge 2024 and Babe Ruth 1920, from production read-only (2026-12-04).

Standalone, no pytest. Run: <backend python> backend/tests/test_batting_derived_woba.py
"""
import os
import sys
import types

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ.setdefault("DATABASE_URL", "postgresql://x@localhost/x")    # unreachable on purpose
import data_service                                                # noqa: E402
import lahman_load                                                 # noqa: E402

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


SEASONS = {   # name: (AB, H, 2B, 3B, HR, BB, IBB, HBP, SF, SH, SO, correct wOBA, the stored inflated one)
    "Aaron Judge 2024": (559, 180, 36, 1, 58, 133, 20, 9, 2, 0, 171, 0.482, 0.626),
    "Babe Ruth 1920":   (457, 172, 36, 9, 54, 150, 36, 3, 0, 0, 80, 0.557, 0.746),
}

for name, (ab, h, d, t, hr, bb, ibb, hbp, sf, sh, so, want, stored) in SEASONS.items():
    print(name)
    got = lahman_load._batting_derived(ab=ab, h=h, doubles=d, triples=t, hr=hr, bb=bb, ibb=ibb,
                                       hbp=hbp, so=so, sf=sf, sh=sh)["wOBA"]
    check(f"wOBA {want} (was stored as {stored})", got == want, got)
    agg = types.SimpleNamespace(AB=ab, H=h, doubles=d, triples=t, HR=hr, BB=bb, IBB=ibb, HBP=hbp, SF=sf)
    server = round(data_service._career_value(agg, "wOBA", True), 3)
    check("the same as the server's own wOBA formula", got == server, (got, server))

print("no walks or extra-base hits: the two formulas can't differ")
got = lahman_load._batting_derived(ab=10, h=3, doubles=0, triples=0, hr=0, bb=0, ibb=0,
                                   hbp=0, so=2, sf=0, sh=0)["wOBA"]
check("3 singles in 10 AB = 0.89 × 3 / 10", got == round(0.89 * 3 / 10, 3), got)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if results and all(results) else 1)
