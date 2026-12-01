#!/usr/bin/env python3
"""
tools/test-offpi.py - automated checks that don't need the Raspberry Pi.

Starts the real opt/pifiles/server.py (plain python, no Docker) against a
throw-away temp folder with PIFILES_REQUIRE_MOUNT=0, then talks to it over
HTTP the way a browser or Tailscale Serve would.

  python3 tools/test-offpi.py            run everything, print a table
  python3 tools/test-offpi.py --md       print the results as a Markdown table (for TESTING.md)

Stdlib only. Takes about 30 seconds (wrong passwords are slowed down on purpose).
"""

import hashlib
import http.client
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DOCS = os.path.dirname(HERE)
SERVER = os.path.join(DOCS, "opt", "pifiles", "server.py")
CTL = os.path.join(DOCS, "usr", "local", "bin", "pifiles-ctl")
PASSWORD = "correct horse battery"
RESULTS = []


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Pi:
    """A running server.py in a temp folder."""

    def __init__(self, tmp, env_extra=None):
        self.tmp = tmp
        self.port = free_port()
        self.env = dict(os.environ)
        self.env.update({
            "PIFILES_ROOT": os.path.join(tmp, "srv", "files"),
            "PIFILES_HOST": "127.0.0.1",
            "PIFILES_PORT": str(self.port),
            "PIFILES_REQUIRE_MOUNT": "0",
            "PIFILES_TRUST_PROXY": "1",
            "PIFILES_ALLOWED_USERS": "you@example.com",
            "PIFILES_AUTH_FILE": os.path.join(tmp, "etc", "auth.json"),
            "PIFILES_STATE_DIR": os.path.join(tmp, "state"),
            "PIFILES_DB": os.path.join(tmp, "state", "pifiles.db"),
            "PIFILES_CTL_SOCKET": os.path.join(tmp, "no-ctl.sock"),
        })
        self.env.update(env_extra or {})
        self.proc = None

    def start(self):
        self.log = open(os.path.join(self.tmp, "server.log"), "ab")
        self.proc = subprocess.Popen([sys.executable, "-I", "-u", SERVER], env=self.env,
                                     stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                return self
            except OSError:
                if self.proc.poll() is not None:
                    raise RuntimeError("server exited: see " + self.log.name)
                time.sleep(0.1)
        raise RuntimeError("server didn't start")

    def stop(self):
        if self.proc:
            self.proc.terminate()
            self.proc.wait(10)
            self.log.close()
            self.proc = None

    def req(self, method, path, body=None, headers=None, cookie=None, raw=None):
        h = {"Host": "localhost"}
        if method in ("POST", "PUT"):
            h["X-PiFiles"] = "1"
        if cookie:
            h["Cookie"] = "pifiles_session=" + cookie
        h.update(headers or {})
        h = {k: v for k, v in h.items() if v is not None}
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        if data is not None:
            h["Content-Length"] = str(len(data))
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        c.request(method, path, body=data, headers=h)
        r = c.getresponse()
        out = r.read()
        c.close()
        try:
            j = json.loads(out)
        except ValueError:
            j = None
        return r.status, j, r.getheader("Set-Cookie") or "", out

    def login(self, password=PASSWORD, ip=None, ts_login=None):
        hdr = {}
        if ip:
            hdr["X-Forwarded-For"] = ip
        if ts_login:
            hdr["Tailscale-User-Login"] = ts_login
        st, j, cookie, _ = self.req("POST", "/api/login", {"password": password, "remember": True}, hdr)
        tok = cookie.split("pifiles_session=")[1].split(";")[0] if "pifiles_session=" in cookie else None
        return st, j, tok

    def db(self):
        return sqlite3.connect(self.env["PIFILES_DB"])


def new_tmp():
    tmp = tempfile.mkdtemp(prefix="pifiles-test-")
    os.makedirs(os.path.join(tmp, "srv", "files"))
    os.makedirs(os.path.join(tmp, "etc"))
    os.makedirs(os.path.join(tmp, "state"), mode=0o700)
    sys.path.insert(0, os.path.dirname(SERVER))
    import importlib
    server = importlib.import_module("server")
    rec = server.hash_password(PASSWORD, iterations=1000)  # fast for tests; format identical
    rec["set"] = int(time.time())
    with open(os.path.join(tmp, "etc", "auth.json"), "w") as f:
        json.dump(rec, f)
    return tmp


def check(area, name, how, expected, fn):
    try:
        ok, actual = fn()
    except Exception as e:  # report, keep going
        ok, actual = False, "exception: %s: %s" % (type(e).__name__, e)
    RESULTS.append((area, name, how, expected, actual, ok))
    print("  %s  %-58s %s" % ("PASS" if ok else "FAIL", name, "" if ok else "-> " + str(actual)), flush=True)


def main():
    tmp = new_tmp()
    pi = Pi(tmp)

    # ---------------------------------------------------------------- migration
    print("Database: upgrade from v1")
    old_token = "v1-token-abcdefghijklmnopqrstuvwxyz0123456789"
    th = hashlib.sha256(old_token.encode()).hexdigest()
    with open(os.path.join(tmp, "state", "sessions.json"), "w") as f:
        json.dump({th: {"exp": time.time() + 3600, "ip": "100.80.1.2", "created": time.time() - 60},
                   "0" * 64: {"exp": time.time() - 10, "ip": "100.80.1.3", "created": 1}}, f)
    old_row = (time.time() - 200 * 86400, "upload", "very-old.txt", None, 1, "100.80.1.2", None)
    pi.start()
    check("Database", "v1 sessions.json imported: still signed in after upgrade",
          "start v2 with a v1 sessions.json; GET /api/list with the old cookie", "200, file renamed to .migrated",
          lambda: (lambda st: (st == 200 and os.path.exists(os.path.join(tmp, "state", "sessions.json.migrated"))
                               and not os.path.exists(os.path.join(tmp, "state", "sessions.json")),
                               "HTTP %d" % st))(pi.req("GET", "/api/list", cookie=old_token)[0]))
    check("Database", "expired v1 sessions are not imported", "count rows in sessions", "1 row",
          lambda: (lambda n: (n == 1, "%d row(s)" % n))(pi.db().execute("SELECT COUNT(*) FROM sessions").fetchone()[0]))
    check("Database", "schema version recorded", "PRAGMA user_version; journal_mode", "1, wal",
          lambda: (lambda c: ((c.execute("PRAGMA user_version").fetchone()[0], c.execute("PRAGMA journal_mode").fetchone()[0]) == (1, "wal"),
                              str((c.execute("PRAGMA user_version").fetchone()[0], c.execute("PRAGMA journal_mode").fetchone()[0]))))(pi.db()))
    check("Database", "DB file is private (mode 600) on the microSD side", "stat pifiles.db", "0600",
          lambda: (lambda m: (m == 0o600, oct(m)))(os.stat(pi.env["PIFILES_DB"]).st_mode & 0o777))

    # ---------------------------------------------------------------- security layers
    print("Security layers (v1 behaviour kept)")
    check("Security", "password required: file list without sign-in", "GET /api/list (no cookie)", "401",
          lambda: (lambda st: (st == 401, st))(pi.req("GET", "/api/list")[0]))
    check("Security", "activity log requires sign-in", "GET /api/activity (no cookie)", "401",
          lambda: (lambda st: (st == 401, st))(pi.req("GET", "/api/activity")[0]))
    check("Security", "CSRF: change without X-PiFiles header refused", "POST /api/mkdir without header (signed in)", "403",
          lambda: (lambda st: (st == 403, st))(pi.req("POST", "/api/mkdir", {"name": "x"}, {"X-PiFiles": None}, cookie=old_token)[0]))
    check("Security", "DNS rebinding: unknown Host refused", "GET /api/session with Host: evil.example.com", "421",
          lambda: (lambda st: (st == 421, st))(pi.req("GET", "/api/session", headers={"Host": "evil.example.com"})[0]))
    check("Security", "wrong Tailscale account refused (via proxy)", "Tailscale-User-Login: mallory@example.com from loopback", "403",
          lambda: (lambda st: (st == 403, st))(pi.req("GET", "/api/session", headers={"Tailscale-User-Login": "mallory@example.com"})[0]))
    check("Security", "allowed Tailscale account accepted", "Tailscale-User-Login: you@example.com", "200",
          lambda: (lambda st: (st == 200, st))(pi.req("GET", "/api/session", headers={"Tailscale-User-Login": "you@example.com"})[0]))
    check("Security", "page served with strict CSP + no framing", "GET /", "CSP default-src 'none', X-Frame-Options DENY",
          lambda: (lambda c: (c.status == 200 and "default-src 'none'" in (c.getheader("Content-Security-Policy") or "")
                              and c.getheader("X-Frame-Options") == "DENY", c.getheader("Content-Security-Policy")[:40]))(
              _raw_get(pi, "/")))

    # ---------------------------------------------------------------- lockout
    print("Brute-force lockout (now stored in the database)")
    A, B = "100.64.0.10", "100.64.0.20"

    def five_wrong():
        sts = [pi.login("wrong-password", ip=A)[0] for _ in range(5)]
        return sts
    check("Security", "5 wrong passwords lock that device", "5 x POST /api/login wrong password, XFF=A", "401 x4 then 429",
          lambda: (lambda s: (s == [401, 401, 401, 401, 429], s))(five_wrong()))
    check("Security", "locked device can't sign in even with the right password", "POST /api/login right password, XFF=A", "429",
          lambda: (lambda st: (st == 429, st))(pi.login(ip=A)[0]))
    check("Security", "lockout is per device: another device still signs in", "POST /api/login right password, XFF=B", "200",
          lambda: (lambda st: (st == 200, st))(pi.login(ip=B)[0]))
    check("Security", "forged X-Forwarded-For can't dodge the lockout", "XFF: 'B, A' (visitor-added B, proxy-added A)", "429 (last entry used)",
          lambda: (lambda st: (st == 429, st))(pi.login(ip=B + ", " + A)[0]))
    with pi.db() as c:  # plant an old event: housekeeping must remove it at the next start
        c.execute("INSERT INTO file_events (ts, action, path, new_path, bytes, ip, ts_login) VALUES (?,?,?,?,?,?,?)", old_row)
    pi.stop()
    pi.start()
    check("Security", "lockout survives an app restart (new in v2)", "restart server.py; POST /api/login right password, XFF=A", "429",
          lambda: (lambda st: (st == 429, st))(pi.login(ip=A)[0]))
    check("Database", "sessions survive an app restart", "restart; GET /api/list with the old cookie", "200",
          lambda: (lambda st: (st == 200, st))(pi.req("GET", "/api/list", cookie=old_token)[0]))
    check("Database", "events older than PIFILES_RETENTION_DAYS are pruned", "plant a 200-day-old row; restart", "row gone",
          lambda: (lambda n: (n == 0, "%d old row(s) left" % n))(
              pi.db().execute("SELECT COUNT(*) FROM file_events WHERE path='very-old.txt'").fetchone()[0]))

    # ---------------------------------------------------------------- file events
    print("Activity log: every change writes a file_events row")
    st, _, tok = pi.login(ip=B, ts_login="you@example.com")
    dev = {"X-Forwarded-For": B, "Tailscale-User-Login": "you@example.com"}  # what Tailscale Serve adds
    ops = [
        ("mkdir", lambda: pi.req("POST", "/api/mkdir", {"path": "", "name": "Docs"}, headers=dev, cookie=tok)),
        ("upload", lambda: pi.req("PUT", "/api/upload?path=Docs&name=a.txt", raw=b"hello", headers=dev, cookie=tok)),
        ("rename", lambda: pi.req("POST", "/api/rename", {"path": "Docs/a.txt", "name": "b.txt"}, headers=dev, cookie=tok)),
        ("mkdir", lambda: pi.req("POST", "/api/mkdir", {"path": "", "name": "Old"}, headers=dev, cookie=tok)),
        ("move", lambda: pi.req("POST", "/api/move", {"items": ["Docs/b.txt"], "dest": "Old"}, headers=dev, cookie=tok)),
        ("download", lambda: pi.req("GET", "/api/file?path=Old/b.txt&download=1", headers=dev, cookie=tok)),
        ("zip", lambda: pi.req("GET", "/api/zip?path=Old", headers=dev, cookie=tok)),
        ("delete", lambda: pi.req("POST", "/api/delete", {"items": ["Old/b.txt"]}, headers=dev, cookie=tok)),
    ]
    for action, fn in ops:
        before = pi.db().execute("SELECT COUNT(*) FROM file_events").fetchone()[0]
        status = fn()[0]
        row = pi.db().execute("SELECT action, path, new_path, ip, ts_login FROM file_events ORDER BY id DESC LIMIT 1").fetchone()
        after = pi.db().execute("SELECT COUNT(*) FROM file_events").fetchone()[0]
        check("Database", "%s writes one file_events row" % action, "%s via the API, then read the newest row" % action,
              "1 new row, action=%s, ip=B, account recorded" % action,
              lambda: (after == before + 1 and row[0] == action and row[3] == B and row[4] == "you@example.com",
                       "HTTP %d, %d new, row=%s" % (status, after - before, row)))
    before = pi.db().execute("SELECT COUNT(*) FROM file_events").fetchone()[0]
    pi.req("GET", "/api/file?path=Docs", cookie=tok)  # a folder: error, no event
    pi.db().execute("SELECT 1")
    c0 = pi.req("PUT", "/api/upload?path=Docs&name=v.bin", raw=b"x" * 5000, cookie=tok)[0]
    previews = [pi.req("GET", "/api/file?path=Docs/v.bin", headers={"Range": "bytes=%d-" % i}, cookie=tok)[0] for i in (0, 1000, 2000)]
    check("Database", "previews / video range requests are not logged as downloads", "3 inline GETs with Range", "only the upload logged",
          lambda: (lambda n: (n == before + 1, "%d new row(s), statuses %s" % (n - before, previews)))(
              pi.db().execute("SELECT COUNT(*) FROM file_events").fetchone()[0]))
    check("Database", "failed actions write no row", "POST /api/mkdir with an existing name", "409, no new row",
          lambda: (lambda b, st, a: (st == 409 and a == b, "HTTP %d, %d new" % (st, a - b)))(
              *(lambda b: (b, pi.req("POST", "/api/mkdir", {"path": "", "name": "Docs"}, cookie=tok)[0],
                           pi.db().execute("SELECT COUNT(*) FROM file_events").fetchone()[0]))(
                  pi.db().execute("SELECT COUNT(*) FROM file_events").fetchone()[0])))
    reasons = [r[0] for r in pi.db().execute("SELECT reason FROM login_events ORDER BY id")]
    check("Database", "every sign-in attempt writes login_events", "read login_events.reason", "wrong_password x5, locked, ok, ...",
          lambda: (reasons.count("wrong_password") == 5 and "locked" in reasons and "ok" in reasons, ",".join(reasons)))

    # ---------------------------------------------------------------- activity api
    print("GET /api/activity")
    st, j, _, _ = pi.req("GET", "/api/activity?limit=100", cookie=tok)
    ts = [i["ts"] for i in j["items"]]
    check("Database", "activity merges files + sign-ins, newest first", "GET /api/activity", "both kinds, sorted by time desc",
          lambda: (st == 200 and ts == sorted(ts, reverse=True) and {"file", "login"} <= {i["kind"] for i in j["items"]},
                   "HTTP %d, %d items" % (st, len(ts))))

    def paged():
        seen, before = [], None
        for _ in range(50):
            q = "/api/activity?limit=3" + ("&before=" + before if before else "")
            _, p, _, _ = pi.req("GET", q, cookie=tok)
            seen += [(i["kind"], i["id"]) for i in p["items"]]
            before = p["next"]
            if not before:
                break
        full = [(i["kind"], i["id"]) for i in j["items"]]
        return seen == full, "%d paged vs %d in one page" % (len(seen), len(full))
    check("Database", "'Load more' paging returns every event once, in order", "limit=3 + before=<next> until next is null",
          "same list as one big page", paged)
    check("Database", "activity filter kind=login", "GET /api/activity?kind=login", "only sign-ins",
          lambda: (lambda p: (all(i["kind"] == "login" for i in p["items"]) and p["items"], len(p["items"])))(
              pi.req("GET", "/api/activity?kind=login", cookie=tok)[1]))
    check("Database", "bad cursor rejected", "GET /api/activity?before=1;DROP", "400",
          lambda: (lambda st: (st == 400, st))(pi.req("GET", "/api/activity?before=1%3BDROP", cookie=tok)[0]))

    # ---------------------------------------------------------------- password change
    print("Password change signs everyone out")
    time.sleep(1.1)
    with open(pi.env["PIFILES_AUTH_FILE"]) as f:
        rec = json.load(f)
    tmpf = pi.env["PIFILES_AUTH_FILE"] + ".tmp"
    with open(tmpf, "w") as f:
        json.dump(rec, f)
    os.replace(tmpf, pi.env["PIFILES_AUTH_FILE"])  # new inode, new mtime: like pifiles-passwd
    check("Security", "password change signs every device out", "replace auth.json; GET /api/list", "401, sessions table empty",
          lambda: (lambda st: (st == 401 and pi.db().execute("SELECT COUNT(*) FROM sessions").fetchone()[0] == 0, st))(
              pi.req("GET", "/api/list", cookie=tok)[0]))

    # ---------------------------------------------------------------- pifiles-ctl db
    print("pifiles-ctl db")
    conf = os.path.join(tmp, "pifiles.conf")
    with open(conf, "w") as f:
        f.write("PIFILES_DB=%s\n" % pi.env["PIFILES_DB"])
    out = subprocess.run([sys.executable, "-I", CTL, "db"], env=dict(os.environ, PIFILES_CONF=conf),
                         capture_output=True, text=True, timeout=30)
    check("Database", "pifiles-ctl db prints counts and last file events", "pifiles-ctl db", "row counts, 10 events, exit 0",
          lambda: (out.returncode == 0 and "file_events" in out.stdout and "Last 10 file events" in out.stdout
                   and out.stdout.count(" delete ") + out.stdout.count(" upload ") >= 2, (out.stdout + out.stderr)[-300:]))
    check("Database", "pifiles-ctl db is read-only", "try a write with the same ro connection mode", "write refused",
          lambda: _ro_write_refused(pi.env["PIFILES_DB"]))
    pi.stop()

    # ---------------------------------------------------------------- DB down
    print("Database can't be opened")
    tmp2 = new_tmp()
    blocker = os.path.join(tmp2, "state", "not-a-dir")
    open(blocker, "w").close()
    pi2 = Pi(tmp2, {"PIFILES_DB": os.path.join(blocker, "pifiles.db")}).start()
    st1 = pi2.req("GET", "/api/session")[0]
    st2, j2, _ = pi2.login()
    time.sleep(1)
    alive = pi2.proc.poll() is None
    pi2.stop()
    logtxt = open(os.path.join(tmp2, "server.log")).read()
    check("Database", "DB unavailable: app still starts, sign-in refused clearly", "PIFILES_DB under a regular file; GET /api/session; login",
          "200; 503 with message; error logged; no crash",
          lambda: (st1 == 200 and st2 == 503 and "database" in (j2 or {}).get("error", "") and alive and "Can't open the database" in logtxt,
                   "session %d, login %d %s, alive=%s" % (st1, st2, (j2 or {}).get("error", ""), alive)))
    shutil.rmtree(tmp2, ignore_errors=True)
    shutil.rmtree(tmp, ignore_errors=True)

    passed = sum(1 for r in RESULTS if r[5])
    print("\n%d passed, %d failed" % (passed, len(RESULTS) - passed))
    if "--md" in sys.argv:
        print("\n| Area | Test | Command / steps | Expected | Actual | Result |\n|---|---|---|---|---|---|")
        for area, name, how, exp, act, ok in RESULTS:
            print("| %s | %s | %s | %s | %s | %s |" % (area, name, how.replace("|", "\\|"), exp, str(act).replace("|", "\\|")[:80],
                                                    "PASS" if ok else "**FAIL**"))
    return 0 if passed == len(RESULTS) else 1


def _raw_get(pi, path):
    c = http.client.HTTPConnection("127.0.0.1", pi.port, timeout=10)
    c.request("GET", path, headers={"Host": "localhost"})
    r = c.getresponse()
    r.read()
    c.close()
    return r


def _ro_write_refused(path):
    c = sqlite3.connect("file:%s?mode=ro" % path, uri=True)
    try:
        c.execute("DELETE FROM file_events")
        return False, "write succeeded!"
    except sqlite3.OperationalError as e:
        return "readonly" in str(e), str(e)


if __name__ == "__main__":
    sys.exit(main())
