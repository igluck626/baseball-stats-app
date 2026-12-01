#!/usr/bin/env python3
"""The privacy policy and support pages (GET /privacy, /support) and the 12-month Ask record limit.

⚠️ THE CHECKS THAT MATTER:
  • /privacy and /support answer with the real pages (App Store Connect and the app link to them), with no
    placeholder left in them, and the policy states the 12-month limit it promises
  • the nightly deletes Ask records older than 12 months — and only those — from public.ask_log

Embedded Postgres for the deletion (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_privacy_pages.py
"""
import datetime
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"          # unreachable on purpose
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import main  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

print("the pages")
c = TestClient(main.app)
p = c.get("/privacy")
check("/privacy answers with the policy", p.status_code == 200 and "Privacy Policy" in p.text
      and p.headers["content-type"].startswith("text/html"), p.status_code)
check("...no placeholder left in it", not re.search(r"\[(DATE|SUPPORT EMAIL)\]", p.text))
check("...it names Anthropic, balldontlie and the 12-month limit",
      all(w in p.text for w in ("Anthropic", "balldontlie", "after 12 months")))
s = c.get("/support")
check("/support answers with the support page, linking the policy", s.status_code == 200 and 'href="/privacy"' in s.text)
check("both are user pages (not under /admin, so no token needed)", p.status_code == 200 and s.status_code == 200)

print("the 12-month limit")
src = open(os.path.join(HERE, "..", "api", "main.py")).read()
m = re.search(r'"DELETE FROM public\.ask_log WHERE created_at < now\(\) - interval \'365 days\'"', src)
check("the nightly deletes from public.ask_log rows older than 365 days", m is not None)
check("...and it runs inside the nightly (before the reconciliation phase)",
      m is not None and src.find("[nightly] starting reconciliation phase") > m.start() > src.find("def _run_nightly_update"))

try:
    import pgserver
except ImportError:
    pgserver = None
if pgserver is None:
    check("pgserver installed", False, "pip install pgserver")
else:
    from sqlalchemy import create_engine, text
    from database.models import AskLog
    srv = pgserver.get_server(tempfile.mkdtemp(prefix="ask_retention_"), cleanup_mode="stop")
    eng = create_engine(srv.get_uri())
    AskLog.__table__.create(eng)
    now = datetime.datetime.utcnow()
    with eng.begin() as conn:
        for i, days in enumerate((400, 366, 364, 10)):
            conn.execute(text("INSERT INTO ask_log (id, created_at, question) VALUES (:i, :t, :q)"),
                         {"i": i, "t": now - datetime.timedelta(days=days), "q": f"q{days}"})
        gone = conn.execute(text("DELETE FROM public.ask_log WHERE created_at < now() - interval '365 days'")).rowcount
        left = sorted(r[0] for r in conn.execute(text("SELECT question FROM ask_log")))
    check("records 400 and 366 days old go; 364 and 10 days old stay", gone == 2 and left == ["q10", "q364"], (gone, left))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
