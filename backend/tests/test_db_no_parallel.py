#!/usr/bin/env python3
"""The server's database connections run without parallel query (2026-12-02).

⚠️ THE CHECKS THAT MATTER:
  • every connection from the shared engine has max_parallel_workers_per_gather = 0 — parallel workers'
    shared-memory scratch area filled on the database machine and career leaderboards failed with
    "No space left on device"
  • a PGOPTIONS already set is KEPT, not replaced: '-c default_transaction_read_only=on' is the read-only
    guard on every local check against production, and libpq's `options` would otherwise override it

Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest.
Run: <backend python> backend/tests/test_db_no_parallel.py
"""
import importlib
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


try:
    import pgserver
except ImportError:
    pgserver = None
if pgserver is None:
    check("pgserver installed", False, "pip install pgserver")
else:
    from sqlalchemy import text
    srv = pgserver.get_server(tempfile.mkdtemp(prefix="no_parallel_"), cleanup_mode="stop")
    os.environ["DATABASE_URL"] = srv.get_uri()

    def show(*names):
        import database.connection as connection
        importlib.reload(connection)                       # the engine is built at import, from the env
        with connection.get_session() as s:
            return [s.execute(text(f"SHOW {n}")).scalar() for n in names]

    os.environ.pop("PGOPTIONS", None)
    par, jit = show("max_parallel_workers_per_gather", "jit")
    check("no PGOPTIONS: the engine's connections have parallel query off", par == "0", par)
    check("  ...and JIT off (it compiled every small query for 165 ms)", jit == "off", jit)

    os.environ["PGOPTIONS"] = "-c default_transaction_read_only=on"
    par, ro = show("max_parallel_workers_per_gather", "default_transaction_read_only")
    check("with PGOPTIONS read-only: parallel query off AND still read-only (the guard survives)",
          par == "0" and ro == "on", (par, ro))
    import database.connection as connection
    try:
        with connection.get_session() as s:
            s.execute(text("CREATE TABLE should_not_exist (x int)"))
        check("...a write is refused", False, "the write went through")
    except Exception as exc:
        check("...a write is refused", "read-only" in str(exc), str(exc)[:120])
    os.environ.pop("PGOPTIONS", None)

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
