#!/usr/bin/env python3
"""The admin lock can't be talked past, and nothing public hands out our internals.

Real uvicorn on localhost and raw sockets: a test client would tidy the Host header that the attack
depends on (CVE-2026-48710: `request.url` is built from Host, so `Host: a?` hid /admin from a check on it).

Run: <backend python> backend/tests/test_security_guards.py
"""
import json
import os
import re
import socket
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, "..")]
os.environ.pop("DATABASE_URL", None)
os.environ["ADMIN_TOKEN"] = "test-token"
os.environ["ANTHROPIC_API_KEY"] = "unused-in-this-test"
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


import uvicorn  # noqa: E402
import main  # noqa: E402

with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    PORT = s.getsockname()[1]
server = uvicorn.Server(uvicorn.Config(main.app, host="127.0.0.1", port=PORT, log_level="critical", lifespan="off"))
threading.Thread(target=server.run, daemon=True).start()
for _ in range(100):
    if server.started:
        break
    time.sleep(0.05)


def raw(method, path, host="localhost", headers=(), body=b""):
    k = socket.create_connection(("127.0.0.1", PORT), timeout=20)
    head = [f"{method} {path} HTTP/1.1", f"Host: {host}", "Connection: close", *headers]
    if body:
        head += ["Content-Type: application/json", f"Content-Length: {len(body)}"]
    k.sendall("\r\n".join(head).encode() + b"\r\n\r\n" + body)
    out = b""
    while chunk := k.recv(65536):
        out += chunk
    return int(out.split(b" ", 2)[1]), out.split(b"\r\n\r\n", 1)[1]


check("the token opens an admin route", raw("GET", "/admin/env-check", headers=["X-Admin-Token: test-token"])[0] == 200)
check("no token, or a wrong one, is a 404", {raw("GET", "/admin/env-check")[0],
                                             raw("GET", "/admin/env-check", headers=["X-Admin-Token: x"])[0]} == {404})
got = {h: raw("GET", "/admin/env-check", host=h)[0] for h in ("a?", "a#", "a/x", "a/?", "a/x?", "a/season/current?", "a\\x")}
check("no Host header gets past the lock", all(c in (400, 404) for c in got.values()), got)
odd = {p: raw("GET", p)[0] for p in ("//admin/env-check", "/%61dmin/env-check", "/admin//env-check", "/./admin/env-check",
                                     "/ADMIN/env-check", "/x/../admin/env-check")}
check("...nor an odd spelling of the path", all(c in (400, 404) for c in odd.values()), odd)
check("the API's own route list isn't public", {raw("GET", p)[0] for p in ("/docs", "/redoc", "/openapi.json")} == {404})
c, b = raw("POST", "/ask", body=json.dumps({"question": "how many homers " * 100}).encode())
check("a very long question is refused before it costs anything", c == 400 and b"500 characters" in b, (c, b[:200]))
c, b = raw("GET", "/bdl/mlb/v1/../../../admin/env-check")
check("the balldontlie pass-through forwards only its own list", c == 404 and raw("GET", "/bdl/mlb/v1/players")[0] == 404)

src = open(os.path.join(HERE, "..", "api", "main.py")).read()
check("no check reads request.url.path", "request.url.path" not in re.sub(r"#.*", "", src))

# No key in the tracked files: the shapes of the services we use. Prints file names only.
root = os.path.join(HERE, "..", "..")
KEYS = re.compile(rb"\bsk-[A-Za-z0-9_-]{20,}|\bgh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{30,}|\bAKIA[0-9A-Z]{16}\b|-----BEGIN [A-Z ]*PRIVATE KEY"
                  rb"|postgres(?:ql)?://[^:\s/\"'<>{}$]+:[^@\s\"'<>{}$]{8,}@"
                  rb"|(?i:key|token|authorization|bdl)[^\n]{0,60}?[\"'= ][0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
bad, n = [], 0
for d, dirs, files in os.walk(root):
    dirs[:] = [x for x in dirs if x not in (".git", ".claude", "venv", ".venv", "node_modules", "__pycache__", "build", "DerivedData")]
    for f in files:
        if f.endswith((".py", ".swift", ".yml", ".yaml", ".md", ".json", ".plist", ".xcconfig", ".pbxproj", ".html", ".toml", ".txt", ".sh")):
            n += 1
            if KEYS.search(open(os.path.join(d, f), "rb").read()):
                bad.append(os.path.relpath(os.path.join(d, f), root))
check(f"no key in any of {n} source files", not bad and n > 100, bad)

print(f"\n{sum(results)}/{len(results)} passed")
sys.stdout.flush()
os._exit(0 if all(results) else 1)
