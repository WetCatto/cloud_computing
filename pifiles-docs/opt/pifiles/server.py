#!/usr/bin/env python3
"""
PiFiles - a small self-hosted file storage web app for a Raspberry Pi.

* Uses only the Python standard library (no pip installs).
* Serves one storage folder (PIFILES_ROOT, default /srv/files) and nothing else.
  The app, its config and its logs live elsewhere (microSD), so the storage
  drive holds only your files.
* Refuses to read or write when the storage drive isn't mounted, so nothing
  ever lands on the microSD card by accident.
* Only answers requests coming from your Tailscale network (and localhost).

Settings (environment variables, normally set in /etc/pifiles.conf):
  PIFILES_ROOT           storage folder                  (default /srv/files)
  PIFILES_HOST           address to listen on            (default ::  = all)
  PIFILES_PORT           port                            (default 8000)
  PIFILES_ALLOW          comma-separated allowed networks (default: Tailscale + localhost)
  PIFILES_REQUIRE_MOUNT  1 = storage must be a mount point (default 1)
  PIFILES_EXTRA_HOSTS    extra Host names to accept, comma-separated
  PIFILES_AUTH_FILE      password hash file               (default /etc/pifiles/auth.json)
  PIFILES_STATE_DIR      app state folder on the microSD   (default /var/lib/pifiles)
  PIFILES_DB             SQLite database                  (default STATE_DIR/pifiles.db)
  PIFILES_RETENTION_DAYS keep activity history this long  (default 180)
  PIFILES_TRUST_PROXY    1 = trust Tailscale Serve headers from localhost (default 1)
  PIFILES_ALLOWED_USERS  Tailscale logins allowed through the proxy, comma-separated

Database (SQLite, on the microSD, never on the USB drive):
  sessions        signed-in browsers (only a SHA-256 of each cookie token)
  login_failures  wrong-password counts per device, so lockouts survive restarts
  login_events    every sign-in attempt
  file_events     every change to your files, plus downloads and zips
  If the database can't be opened, the app still runs but nobody can sign in.

Security layers:
  0. Reverse proxy: Tailscale Serve gives HTTPS and tells the app which
     Tailscale account each visitor uses; only allowed accounts get through.
  1. Network: only Tailscale addresses (and localhost) are answered.
  2. Password: every file operation needs a signed-in session. The password is
     stored as a salted PBKDF2-SHA256 hash; sessions are random tokens kept
     hashed on disk, sent as HttpOnly + SameSite=Strict cookies.
  3. Brute-force protection: repeated wrong passwords lock that device out
     for longer and longer.
  4. Browser protections: Host-header check (DNS rebinding), a custom header on
     every change (CSRF), a strict Content-Security-Policy, no framing.
  5. Confinement: the app runs as an ordinary user in a locked-down container
     (or systemd sandbox) that can write only to the storage drive, its state
     folder and /tmp. Drive and server controls go through pifiles-ctl, which
     accepts only a fixed list of actions over a private socket.

Set or change the password (as root):  python3 server.py set-password
"""

import base64
import errno
import getpass
import hashlib
import hmac
import ipaddress
import json
import logging
import mimetypes
import re
import os
import secrets
import shutil
import socket
import sqlite3
import sys
import threading
import time
import urllib.parse
import zipfile
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "2.0.0"

ROOT = os.path.realpath(os.environ.get("PIFILES_ROOT", "/srv/files"))
HOST = os.environ.get("PIFILES_HOST", "::")
PORT = int(os.environ.get("PIFILES_PORT", "8000"))
REQUIRE_MOUNT = os.environ.get("PIFILES_REQUIRE_MOUNT", "1") == "1"
ALLOW = [
    ipaddress.ip_network(n.strip(), strict=False)
    for n in os.environ.get(
        "PIFILES_ALLOW",
        "127.0.0.0/8,::1/128,100.64.0.0/10,fd7a:115c:a1e0::/48",
    ).split(",")
    if n.strip()
]
TRUST_PROXY = os.environ.get("PIFILES_TRUST_PROXY", "1") == "1"
ALLOWED_USERS = {
    u.strip().lower() for u in os.environ.get("PIFILES_ALLOWED_USERS", "").split(",") if u.strip()
}
EXTRA_HOSTS = {
    h.strip().lower() for h in os.environ.get("PIFILES_EXTRA_HOSTS", "").split(",") if h.strip()
}

AUTH_FILE = os.environ.get("PIFILES_AUTH_FILE", "/etc/pifiles/auth.json")
STATE_DIR = os.environ.get("PIFILES_STATE_DIR") or os.environ.get("STATE_DIRECTORY") or "/var/lib/pifiles"
SESSION_FILE = os.path.join(STATE_DIR.split(":")[0], "sessions.json")   # v1; imported once
DB_PATH = os.environ.get("PIFILES_DB") or os.path.join(STATE_DIR.split(":")[0], "pifiles.db")
try:
    RETENTION_DAYS = max(1, int(os.environ.get("PIFILES_RETENTION_DAYS") or 180))
except ValueError:
    RETENTION_DAYS = 180
FAILURE_FORGET = 24 * 3600         # a device's wrong-password count resets after a quiet day
HOUSEKEEPING_EVERY = 3600
COOKIE = "pifiles_session"
SESSION_SHORT = 12 * 3600          # "keep me signed in" unticked
SESSION_LONG = 30 * 24 * 3600      # "keep me signed in" ticked
PBKDF2_ITERATIONS = 600_000
MIN_PASSWORD = 8

CTL_SOCKET = os.environ.get("PIFILES_CTL_SOCKET", "/run/pifiles-ctl.sock")
CTL_ACTIONS = {"mount", "eject", "off", "stop", "restart", "backup"}

APP_DIR = os.path.dirname(os.path.realpath(__file__))
INDEX_HTML = os.path.join(APP_DIR, "index.html")
DOOM_HTML = os.path.join(APP_DIR, "doom.html")          # easter egg
DOOM_WASM = os.path.join(APP_DIR, "doom", "doom.wasm")
TMP_PREFIX = ".pifiles-upload-"
HIDDEN_AT_ROOT = {"lost+found"}
CHUNK = 1024 * 1024
FREE_SPACE_MARGIN = 32 * 1024 * 1024
SEARCH_LIMIT = 500

log = logging.getLogger("pifiles")


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


# --------------------------------------------------------------------------- #
# Storage helpers
# --------------------------------------------------------------------------- #
def storage_ready():
    if not os.path.isdir(ROOT):
        return False
    return os.path.ismount(ROOT) if REQUIRE_MOUNT else True


def require_storage():
    if not storage_ready():
        raise ApiError(
            HTTPStatus.SERVICE_UNAVAILABLE,
            "The storage drive isn't connected. Plug it in, or open Drive controls to mount it.",
        )


def check_name(name):
    if not isinstance(name, str):
        raise ApiError(HTTPStatus.BAD_REQUEST, "Name must be text")
    name = name.strip()
    if name in ("", "."):
        raise ApiError(HTTPStatus.BAD_REQUEST, "Please enter a name")
    if name == "..":
        raise ApiError(HTTPStatus.BAD_REQUEST, "Invalid name")
    if "/" in name or "\\" in name or "\x00" in name:
        raise ApiError(HTTPStatus.BAD_REQUEST, "Names can't contain / or \\")
    if len(name.encode("utf-8", "surrogateescape")) > 255:
        raise ApiError(HTTPStatus.BAD_REQUEST, "That name is too long")
    if name.startswith(TMP_PREFIX):
        raise ApiError(HTTPStatus.BAD_REQUEST, "That name is reserved")
    return name


def resolve(rel, must_exist=True, follow_last=True):
    """Map a path relative to ROOT onto the disk, refusing anything outside ROOT.

    follow_last=False keeps a final symlink as the link itself (used when
    renaming, moving or deleting, so only the shortcut is affected)."""
    if rel is None:
        rel = ""
    if not isinstance(rel, str) or "\x00" in rel:
        raise ApiError(HTTPStatus.BAD_REQUEST, "Invalid path")
    parts = [p for p in rel.replace("\\", "/").split("/") if p not in ("", ".")]
    if any(p == ".." for p in parts):
        raise ApiError(HTTPStatus.BAD_REQUEST, "Invalid path")
    if not follow_last and parts:
        parent = os.path.realpath(os.path.join(ROOT, *parts[:-1]))
        real = os.path.join(parent, parts[-1])
        if parent != ROOT and not parent.startswith(ROOT + os.sep):
            raise ApiError(HTTPStatus.FORBIDDEN, "That path is outside your storage")
        if must_exist and not os.path.lexists(real):
            raise ApiError(HTTPStatus.NOT_FOUND, "Not found: /" + "/".join(parts))
        return real
    real = os.path.realpath(os.path.join(ROOT, *parts))
    if real != ROOT and not real.startswith(ROOT + os.sep):
        raise ApiError(HTTPStatus.FORBIDDEN, "That path is outside your storage")
    if must_exist and not os.path.lexists(real):
        raise ApiError(HTTPStatus.NOT_FOUND, "Not found: /" + "/".join(parts))
    return real


def rel_of(real):
    r = os.path.relpath(real, ROOT)
    return "" if r == "." else r.replace(os.sep, "/")


def is_hidden(dirpath, name):
    if name.startswith(TMP_PREFIX):
        return True
    return dirpath == ROOT and name in HIDDEN_AT_ROOT


def entry_info(dirpath, name):
    full = os.path.join(dirpath, name)
    if os.path.islink(full):
        target = os.path.realpath(full)
        if target != ROOT and not target.startswith(ROOT + os.sep):
            return None  # hide shortcuts that point outside storage
    try:
        st = os.stat(full)
    except OSError:
        return None
    is_dir = os.path.isdir(full)
    return {
        "name": name,
        "type": "dir" if is_dir else "file",
        "size": 0 if is_dir else st.st_size,
        "mtime": int(st.st_mtime),
    }


def unique_path(path):
    if not os.path.lexists(path):
        return path
    folder, name = os.path.split(path)
    stem, ext = os.path.splitext(name)
    if os.path.isdir(path):
        stem, ext = name, ""
    i = 1
    while True:
        candidate = os.path.join(folder, "%s (%d)%s" % (stem, i, ext))
        if not os.path.lexists(candidate):
            return candidate
        i += 1


def disk_info():
    try:
        du = shutil.disk_usage(ROOT)
        return {"total": du.total, "used": du.used, "free": du.free}
    except OSError:
        return None


def cleanup_stale_uploads():
    """Remove half-finished uploads left behind by a crash or power cut."""
    if not storage_ready():
        return
    removed = 0
    for dirpath, dirnames, filenames in os.walk(ROOT):
        for f in filenames:
            if f.startswith(TMP_PREFIX):
                try:
                    os.remove(os.path.join(dirpath, f))
                    removed += 1
                except OSError:
                    pass
    if removed:
        log.info("Removed %d unfinished upload(s)", removed)


# --------------------------------------------------------------------------- #
# Authentication
# --------------------------------------------------------------------------- #
def hash_password(password, salt=None, iterations=PBKDF2_ITERATIONS):
    salt = salt or secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iterations)
    return {
        "algo": "pbkdf2_sha256",
        "iterations": iterations,
        "salt": base64.b64encode(salt).decode(),
        "hash": base64.b64encode(dk).decode(),
    }


def verify_password(password, rec):
    try:
        salt = base64.b64decode(rec["salt"])
        want = base64.b64decode(rec["hash"])
        got = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, int(rec["iterations"]))
    except (KeyError, ValueError, TypeError):
        return False
    return hmac.compare_digest(got, want)


def _token_id(token):
    return hashlib.sha256(token.encode()).hexdigest()


# --------------------------------------------------------------------------- #
# Database (SQLite on the microSD)
# --------------------------------------------------------------------------- #
class DbError(Exception):
    pass


# Each entry upgrades the schema by one version (PRAGMA user_version).
# Never edit a released entry: add a new one instead.
MIGRATIONS = [
    [   # v1
        """CREATE TABLE sessions (
             token_hash TEXT PRIMARY KEY,
             ip         TEXT NOT NULL,
             ts_login   TEXT,
             created    REAL NOT NULL,
             expires    REAL NOT NULL,
             last_seen  REAL)""",
        "CREATE INDEX sessions_expires ON sessions(expires)",
        """CREATE TABLE login_failures (
             ip           TEXT PRIMARY KEY,
             count        INTEGER NOT NULL,
             locked_until REAL NOT NULL DEFAULT 0,
             last_attempt REAL NOT NULL)""",
        """CREATE TABLE login_events (
             id       INTEGER PRIMARY KEY,
             ts       REAL NOT NULL,
             ip       TEXT NOT NULL,
             ts_login TEXT,
             success  INTEGER NOT NULL,
             reason   TEXT)""",
        """CREATE TABLE file_events (
             id       INTEGER PRIMARY KEY,
             ts       REAL NOT NULL,
             action   TEXT NOT NULL,
             path     TEXT NOT NULL,
             new_path TEXT,
             bytes    INTEGER,
             ip       TEXT NOT NULL,
             ts_login TEXT)""",
        "CREATE INDEX file_events_ts ON file_events(ts)",
    ],
]
FILE_ACTIONS = {"upload", "mkdir", "rename", "move", "delete", "download", "zip"}
LOGIN_REASONS = {"ok", "wrong_password", "locked", "no_password_set"}
SESSION_TOUCH_EVERY = 60  # write last_seen at most once a minute per session


class Db:
    """One SQLite connection shared by all request threads, guarded by a lock.
    Every query is parameterised. Any SQLite or disk error becomes DbError."""

    def __init__(self, path):
        self.path = path
        self.conn = None
        self.error = None
        self.lock = threading.RLock()

    @property
    def ok(self):
        return self.conn is not None

    def open(self):
        try:
            folder = os.path.dirname(self.path)
            if folder:
                os.makedirs(folder, exist_ok=True)
            fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)  # create private, never world-readable
            os.close(fd)
            conn = sqlite3.connect(self.path, timeout=10, isolation_level=None, check_same_thread=False)
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA synchronous=NORMAL")
            conn.execute("PRAGMA foreign_keys=ON")
            conn.execute("PRAGMA busy_timeout=10000")
            self.conn = conn
            self.migrate()
            self.error = None
            log.info("Database %s ready (schema v%d)", self.path, self.version())
        except (sqlite3.Error, OSError) as e:
            self.error = str(e)
            log.error("Can't open the database %s: %s. Sign-in is disabled until this is fixed.", self.path, e)
            if self.conn is not None:
                try:
                    self.conn.close()
                except sqlite3.Error:
                    pass
            self.conn = None
        return self.ok

    def version(self):
        return self.conn.execute("PRAGMA user_version").fetchone()[0]

    def migrate(self):
        with self.lock:
            current = self.version()
            if current > len(MIGRATIONS):
                raise sqlite3.DatabaseError(
                    "database schema v%d is newer than this app (v%d)" % (current, len(MIGRATIONS)))
            for v in range(current, len(MIGRATIONS)):
                self.conn.execute("BEGIN IMMEDIATE")
                try:
                    for stmt in MIGRATIONS[v]:
                        self.conn.execute(stmt)
                    self.conn.execute("PRAGMA user_version=%d" % (v + 1))  # int, not user input
                    self.conn.execute("COMMIT")
                except BaseException:
                    self.conn.execute("ROLLBACK")
                    raise
                log.info("Database upgraded to schema v%d", v + 1)

    def _run(self, fn):
        with self.lock:
            if self.conn is None:
                raise DbError(self.error or "database not open")
            try:
                return fn(self.conn)
            except sqlite3.Error as e:
                log.error("Database error: %s", e)
                raise DbError(str(e))

    def _tx(self, fn):
        def run(c):
            c.execute("BEGIN IMMEDIATE")
            try:
                out = fn(c)
                c.execute("COMMIT")
                return out
            except BaseException:
                c.execute("ROLLBACK")
                raise
        return self._run(run)

    # -- sessions --
    def session_add(self, token_hash, ip, ts_login, created, expires):
        self._run(lambda c: c.execute(
            "INSERT OR REPLACE INTO sessions (token_hash, ip, ts_login, created, expires, last_seen)"
            " VALUES (?, ?, ?, ?, ?, ?)", (token_hash, ip, ts_login or None, created, expires, created)))

    def session_get(self, token_hash):
        """(expires, last_seen) or None."""
        return self._run(lambda c: c.execute(
            "SELECT expires, last_seen FROM sessions WHERE token_hash = ?", (token_hash,)).fetchone())

    def session_touch(self, token_hash, now):
        self._run(lambda c: c.execute(
            "UPDATE sessions SET last_seen = ? WHERE token_hash = ?", (now, token_hash)))

    def session_delete(self, token_hash):
        return self._run(lambda c: c.execute(
            "DELETE FROM sessions WHERE token_hash = ?", (token_hash,)).rowcount)

    def session_delete_all(self):
        return self._run(lambda c: c.execute("DELETE FROM sessions").rowcount)

    def session_count(self, now=None):
        if now is None:
            return self._run(lambda c: c.execute("SELECT COUNT(*) FROM sessions").fetchone()[0])
        return self._run(lambda c: c.execute(
            "SELECT COUNT(*) FROM sessions WHERE expires > ?", (now,)).fetchone()[0])

    def import_sessions(self, rows):
        """rows: (token_hash, ip, created, expires). Only into an empty table."""
        def run(c):
            if c.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]:
                return 0
            c.executemany(
                "INSERT OR IGNORE INTO sessions (token_hash, ip, ts_login, created, expires, last_seen)"
                " VALUES (?, ?, NULL, ?, ?, NULL)", rows)
            return len(rows)
        return self._tx(run)

    # -- brute-force protection --
    def failure_get(self, ip):
        """(count, locked_until) or None."""
        return self._run(lambda c: c.execute(
            "SELECT count, locked_until FROM login_failures WHERE ip = ?", (ip,)).fetchone())

    def failure_note(self, ip, now, lock_for):
        """Add one failure; lock_for(count) gives the lockout length (0 = none).
        Returns the new count. Read-modify-write in one transaction."""
        def run(c):
            row = c.execute("SELECT count, locked_until FROM login_failures WHERE ip = ?", (ip,)).fetchone()
            count = (row[0] if row else 0) + 1
            locked_until = row[1] if row else 0
            secs = lock_for(count)
            if secs:
                locked_until = now + secs
            c.execute("INSERT OR REPLACE INTO login_failures (ip, count, locked_until, last_attempt)"
                      " VALUES (?, ?, ?, ?)", (ip, count, locked_until, now))
            return count
        return self._tx(run)

    def failure_clear(self, ip):
        self._run(lambda c: c.execute("DELETE FROM login_failures WHERE ip = ?", (ip,)))

    # -- events --
    def login_event(self, ts, ip, ts_login, success, reason):
        assert reason in LOGIN_REASONS
        self._run(lambda c: c.execute(
            "INSERT INTO login_events (ts, ip, ts_login, success, reason) VALUES (?, ?, ?, ?, ?)",
            (ts, ip, ts_login or None, 1 if success else 0, reason)))

    def file_event(self, ts, action, path, new_path, nbytes, ip, ts_login):
        assert action in FILE_ACTIONS
        self._run(lambda c: c.execute(
            "INSERT INTO file_events (ts, action, path, new_path, bytes, ip, ts_login)"
            " VALUES (?, ?, ?, ?, ?, ?, ?)", (ts, action, path, new_path, nbytes, ip, ts_login or None)))

    def activity(self, limit, before_file=None, before_login=None, kinds=("file", "login")):
        """Newest first, file and sign-in events merged by time.
        Paging is per table by id (ids only grow), so the cursor holds one id per
        table. Returns (items, (next_before_file, next_before_login) or None)."""
        top = 2 ** 62
        bf = top if before_file is None else before_file
        bl = top if before_login is None else before_login

        def run(c):
            files, logins = [], []
            if "file" in kinds:
                files = [{"kind": "file", "id": r[0], "ts": r[1], "action": r[2], "path": r[3],
                          "new_path": r[4], "bytes": r[5], "ip": r[6], "ts_login": r[7]}
                         for r in c.execute(
                             "SELECT id, ts, action, path, new_path, bytes, ip, ts_login FROM file_events"
                             " WHERE id < ? ORDER BY id DESC LIMIT ?", (bf, limit))]
            if "login" in kinds:
                logins = [{"kind": "login", "id": r[0], "ts": r[1], "action": "sign-in", "ip": r[2],
                           "ts_login": r[3], "success": bool(r[4]), "reason": r[5]}
                          for r in c.execute(
                              "SELECT id, ts, ip, ts_login, success, reason FROM login_events"
                              " WHERE id < ? ORDER BY id DESC LIMIT ?", (bl, limit))]
            items = sorted(files + logins, key=lambda i: (i["ts"], i["kind"] == "file", i["id"]), reverse=True)
            page = items[:limit]
            more = len(items) > limit or len(files) == limit or len(logins) == limit
            if not more:
                return page, None
            nf = min([i["id"] for i in page if i["kind"] == "file"] or [bf])
            nl = min([i["id"] for i in page if i["kind"] == "login"] or [bl])
            return page, (nf, nl)
        return self._run(run)

    def prune(self, now, retention_days):
        cutoff = now - retention_days * 86400
        def run(c):
            n = c.execute("DELETE FROM sessions WHERE expires <= ?", (now,)).rowcount
            n += c.execute("DELETE FROM login_events WHERE ts < ?", (cutoff,)).rowcount
            n += c.execute("DELETE FROM file_events WHERE ts < ?", (cutoff,)).rowcount
            n += c.execute("DELETE FROM login_failures WHERE locked_until < ? AND last_attempt < ?",
                           (now, now - FAILURE_FORGET)).rowcount
            return n
        n = self._tx(run)
        try:  # keep the WAL file small on the microSD
            self._run(lambda c: c.execute("PRAGMA wal_checkpoint(TRUNCATE)"))
        except DbError:
            pass
        return n


DB = None  # created in main()


# --------------------------------------------------------------------------- #
# Authentication: password check, sessions and brute-force lockout
# --------------------------------------------------------------------------- #
def _lockout_seconds(count):
    """1 min after 5 wrong tries, doubling each time, max 1 hour (same as v1)."""
    if count < 5:
        return 0
    return min(3600, 60 * 2 ** min(count - 5, 10))


class Auth:
    """Password check, sessions and brute-force lockout.
    Sessions and failure counts live in the database, so they survive restarts."""

    DB_DOWN = ("Sign-in is unavailable: PiFiles can't open its database. "
               "On the Pi, run: pifiles-ctl applog")

    def __init__(self, db):
        self.db = db
        self.lock = threading.Lock()
        self.record = None
        self.record_mtime = None
        self.load_record()
        self.load_sessions()

    # -- password record --
    def load_record(self):
        try:
            mtime = os.path.getmtime(AUTH_FILE)
        except OSError:
            self.record, self.record_mtime = None, None
            return
        if mtime == self.record_mtime:
            return
        try:
            with open(AUTH_FILE) as f:
                rec = json.load(f)
            changed = self.record_mtime is not None
            self.record, self.record_mtime = rec, mtime
            if changed:  # password changed while running: sign everyone out
                log.info("Password changed; signing out all sessions")
                self.end_all()
        except (OSError, ValueError) as e:
            log.error("Can't read %s: %s", AUTH_FILE, e)
            self.record = None

    def configured(self):
        self.load_record()
        return self.record is not None

    # -- sessions --
    def load_sessions(self):
        """One-time upgrade from v1: import sessions.json into the database,
        so everyone stays signed in, then rename it to sessions.json.migrated."""
        if not os.path.exists(SESSION_FILE) or not self.db.ok:
            return
        try:
            with open(SESSION_FILE) as f:
                data = json.load(f)
            now = time.time()
            rows = [(k, str(v.get("ip", "")), float(v.get("created", now)), float(v["exp"]))
                    for k, v in data.items()
                    if isinstance(v, dict) and re.fullmatch(r"[0-9a-f]{64}", k) and float(v.get("exp", 0)) > now]
        except (OSError, ValueError, TypeError, KeyError) as e:
            log.warning("Couldn't read old %s (%s); skipping the import", SESSION_FILE, e)
            rows = None
        try:
            if rows is not None:
                n = self.db.import_sessions(rows)
                log.info("Imported %d sign-in session(s) from %s", n, SESSION_FILE)
            os.replace(SESSION_FILE, SESSION_FILE + ".migrated")
        except (DbError, OSError) as e:
            log.warning("Session import failed (%s); will retry next start", e)

    def create_session(self, ip, remember, ts_login=""):
        token = secrets.token_urlsafe(32)
        ttl = SESSION_LONG if remember else SESSION_SHORT
        now = time.time()
        self.db.session_add(_token_id(token), str(ip), ts_login, now, now + ttl)  # DbError -> caller
        return token, ttl

    def check_session(self, token):
        if not token or not self.configured():
            return False
        tid = _token_id(token)
        try:
            row = self.db.session_get(tid)
            if not row:
                return False
            now = time.time()
            if row[0] <= now:
                self.db.session_delete(tid)
                return False
            if row[1] is None or now - row[1] > SESSION_TOUCH_EVERY:
                self.db.session_touch(tid, now)
            return True
        except DbError:
            return False

    def end_session(self, token):
        if token:
            try:
                self.db.session_delete(_token_id(token))
            except DbError:
                pass

    def end_all(self):
        try:
            return self.db.session_delete_all()
        except DbError:
            return 0

    # -- brute-force protection --
    def locked_for(self, ip):
        try:
            f = self.db.failure_get(str(ip))
        except DbError:
            return 0
        now = time.time()
        if f and f[1] > now:
            return int(f[1] - now) + 1
        return 0

    def note_failure(self, ip):
        return self.db.failure_note(str(ip), time.time(), _lockout_seconds)

    def note_success(self, ip):
        self.db.failure_clear(str(ip))

    def _event(self, ip, ts_login, success, reason):
        try:
            self.db.login_event(time.time(), str(ip), ts_login, success, reason)
        except DbError:
            pass

    def login(self, ip, password, ts_login=""):
        """Returns (ok, message)."""
        if not self.configured():
            self._event(ip, ts_login, False, "no_password_set")
            return False, "No password is set yet. On the Pi, run: sudo pifiles-passwd"
        if not self.db.ok:
            return False, self.DB_DOWN
        wait = self.locked_for(ip)
        if wait:
            self._event(ip, ts_login, False, "locked")
            return False, "Too many wrong passwords. Try again in %s." % _human_wait(wait)
        try:
            if verify_password(password, self.record):
                self.note_success(ip)
                self._event(ip, ts_login, True, "ok")
                log.info("Sign-in OK from %s", ip)
                return True, ""
            n = self.note_failure(ip)
        except DbError:
            return False, self.DB_DOWN
        self._event(ip, ts_login, False, "wrong_password")
        log.warning("Wrong password from %s (%d in a row)", ip, n)
        time.sleep(1)  # slow down guessing
        wait = self.locked_for(ip)
        if wait:
            return False, "Too many wrong passwords. Try again in %s." % _human_wait(wait)
        left = 5 - n
        return False, "Wrong password." + ((" %d %s left before a lockout." % (left, "try" if left == 1 else "tries")) if left <= 3 else "")


def _human_wait(seconds):
    if seconds < 90:
        return "%d seconds" % seconds
    return "%d minutes" % ((seconds + 59) // 60)


def housekeeping():
    """Hourly: drop expired sessions, old history and stale failure counts,
    and remove unfinished uploads left by a crash."""
    cleanup_stale_uploads()
    while True:
        try:
            if DB.ok:
                n = DB.prune(time.time(), RETENTION_DAYS)
                if n:
                    log.info("Housekeeping removed %d old database row(s)", n)
        except DbError:
            pass
        except Exception:  # never let housekeeping die
            log.exception("Housekeeping failed")
        time.sleep(HOUSEKEEPING_EVERY)


AUTH = None  # created in main()


# --------------------------------------------------------------------------- #
# Drive & server controls (via pifiles-ctl over a private socket)
# --------------------------------------------------------------------------- #
def ctl_call(action, ip, timeout=200):
    """Ask the root-owned pifiles-ctl service to do one allowed action."""
    if not os.path.exists(CTL_SOCKET):
        raise ApiError(HTTPStatus.SERVICE_UNAVAILABLE,
                       "Drive controls aren't installed yet. On the Pi, re-run: "
                       "./setup-pifiles.sh --device /dev/sda --keep-data")
    chunks = []
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(CTL_SOCKET)
        s.sendall(("%s %s\n" % (action, ip)).encode())
        while True:
            b = s.recv(65536)
            if not b:
                break
            chunks.append(b)
    except OSError as e:
        raise ApiError(HTTPStatus.SERVICE_UNAVAILABLE,
                       "Couldn't reach the drive controls (%s)" % (e.strerror or e))
    finally:
        s.close()
    lines = b"".join(chunks).decode("utf-8", "replace").rstrip("\n").split("\n")
    code = None
    if lines and lines[-1].startswith("__EXIT__"):
        try:
            code = int(lines[-1].split()[1])
        except (IndexError, ValueError):
            pass
        lines = lines[:-1]
    return code, "\n".join(lines)


# --------------------------------------------------------------------------- #
# HTTP
# --------------------------------------------------------------------------- #
PUBLIC_ROUTES = {"/", "/index.html", "/api/session", "/api/login", "/doom"}
class _ZipOut:
    """Non-seekable writer so zipfile streams straight to the socket."""

    def __init__(self, wfile):
        self.wfile = wfile

    def write(self, data):
        self.wfile.write(data)
        return len(data)

    def flush(self):
        self.wfile.flush()


class Handler(BaseHTTPRequestHandler):
    server_version = "PiFiles/" + VERSION
    protocol_version = "HTTP/1.1"

    # ---- plumbing --------------------------------------------------------- #
    def log_message(self, fmt, *args):
        who = self.ts_login()
        log.info("%s%s %s", self.real_ip(), " (" + who + ")" if who else "", fmt % args)

    def client_ip(self):
        """The address that actually connected (the proxy, when there is one)."""
        ip = ipaddress.ip_address(self.client_address[0].split("%")[0])
        if ip.version == 6 and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        return ip

    def via_proxy(self):
        return TRUST_PROXY and self.client_ip().is_loopback

    def real_ip(self):
        """The visiting device. Behind Tailscale Serve, only the LAST
        X-Forwarded-For entry is trusted: that is the one the proxy itself
        added, so a visitor can't fake their address by sending their own."""
        ip = self.client_ip()
        if self.via_proxy():
            xff = self.headers.get("X-Forwarded-For") or ""
            last = xff.split(",")[-1].strip() if xff else ""
            if last:
                try:
                    fwd = ipaddress.ip_address(last.strip("[]").split("%")[0])
                    return fwd.ipv4_mapped if fwd.version == 6 and fwd.ipv4_mapped else fwd
                except ValueError:
                    pass
        return ip

    def ts_login(self):
        """Tailscale account of the visitor, as reported by Tailscale Serve
        (which strips any copy of this header the visitor tries to send)."""
        if not self.via_proxy():
            return ""
        return (self.headers.get("Tailscale-User-Login") or "").strip().lower()

    def host_name(self):
        host = (self.headers.get("Host") or "").strip().lower()
        if host.startswith("["):
            return host[1:].split("]")[0]
        return host.split(":")[0] if host.count(":") == 1 else host

    def is_https(self):
        if not self.via_proxy():
            return False
        proto = (self.headers.get("X-Forwarded-Proto") or "").lower()
        return proto == "https" or self.host_name().rstrip(".").endswith(".ts.net")

    def allowed_client(self):
        ip = self.client_ip()
        return any(ip in net for net in ALLOW)

    def allowed_host(self):
        host = (self.headers.get("Host") or "").strip().lower()
        if host.startswith("["):
            host = host[1:].split("]")[0]
        elif host.count(":") == 1:
            host = host.split(":")[0]
        if not host:
            return False
        try:
            ipaddress.ip_address(host)
            return True
        except ValueError:
            pass
        host = host.rstrip(".")
        return (
            "." not in host            # MagicDNS short name, e.g. raspberrypi
            or host.endswith(".ts.net")
            or host == "localhost"
            or host in EXTRA_HOSTS
        )

    def send_json(self, obj, status=HTTPStatus.OK, cookie=None):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if cookie is not None:
            self.set_cookie(*cookie)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_error_json(self, status, message):
        self.close_connection = True
        try:
            self.send_json({"error": message}, status)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def read_json(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > 1024 * 1024:
            raise ApiError(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, "Request too large")
        try:
            data = json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Invalid JSON")
        if not isinstance(data, dict):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Invalid JSON")
        return data

    def query(self):
        return urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query, keep_blank_values=True)

    def q1(self, name, default=""):
        return self.query().get(name, [default])[0]

    def route(self):
        return urllib.parse.urlsplit(self.path).path

    def session_token(self):
        raw = self.headers.get("Cookie") or ""
        for part in raw.split(";"):
            k, _, v = part.strip().partition("=")
            if k == COOKIE:
                return v
        return None

    def signed_in(self):
        return AUTH.check_session(self.session_token())

    def audit(self, action, path, new_path=None, nbytes=None):
        """Record a file event. Never fails the request: the change already happened."""
        try:
            DB.file_event(time.time(), action, path, new_path, nbytes, str(self.real_ip()), self.ts_login())
        except DbError:
            log.warning("Couldn't record %s of /%s in the activity log", action, path)

    def guard(self, mutating):
        if not self.allowed_client():
            raise ApiError(HTTPStatus.FORBIDDEN, "PiFiles only accepts connections from your Tailscale network")
        if not self.allowed_host():
            raise ApiError(HTTPStatus.MISDIRECTED_REQUEST, "Unexpected host name")
        if ALLOWED_USERS:
            login = self.ts_login()
            if login and login not in ALLOWED_USERS:
                log.warning("Refused Tailscale account %s from %s", login, self.real_ip())
                raise ApiError(HTTPStatus.FORBIDDEN,
                               "This Tailscale account (%s) isn't allowed to use PiFiles" % login)
        if mutating and self.headers.get("X-PiFiles") != "1":
            # Blocks other websites from making your browser change files.
            raise ApiError(HTTPStatus.FORBIDDEN, "Missing request header")
        if self.route() not in PUBLIC_ROUTES and not self.signed_in():
            raise ApiError(HTTPStatus.UNAUTHORIZED, "Please sign in")

    def set_cookie(self, token, max_age):
        cookie = "%s=%s; Path=/; HttpOnly; SameSite=Strict" % (COOKIE, token)
        if self.is_https():
            cookie += "; Secure"
        if max_age is not None:
            cookie += "; Max-Age=%d" % max_age
        self.send_header("Set-Cookie", cookie)

    def dispatch(self, table, mutating):
        try:
            self.guard(mutating)
            fn = table.get(self.route())
            if fn is None:
                raise ApiError(HTTPStatus.NOT_FOUND, "Unknown address")
            fn()
        except ApiError as e:
            self.send_error_json(e.status, e.message)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True
        except OSError as e:
            log.warning("OS error: %s", e)
            if e.errno == errno.ENOSPC:
                self.send_error_json(HTTPStatus.INSUFFICIENT_STORAGE, "The storage drive is full")
            elif e.errno in (errno.EACCES, errno.EPERM):
                self.send_error_json(HTTPStatus.FORBIDDEN, "Permission denied on the Pi")
            elif e.errno == errno.EROFS:
                self.send_error_json(HTTPStatus.SERVICE_UNAVAILABLE,
                                     "The storage drive went read-only. It may be failing; check it on the Pi")
            else:
                self.send_error_json(HTTPStatus.INTERNAL_SERVER_ERROR, "Error on the Pi: " + e.strerror)
        except Exception:  # pragma: no cover
            log.exception("Unexpected error")
            self.send_error_json(HTTPStatus.INTERNAL_SERVER_ERROR, "Unexpected error on the Pi")

    def do_GET(self):
        self.dispatch({
            "/": self.page,
            "/index.html": self.page,
            "/api/session": self.api_session,
            "/api/list": self.api_list,
            "/api/search": self.api_search,
            "/api/file": self.api_file,
            "/api/zip": self.api_zip,
            "/api/control/status": self.api_control_status,
            "/api/control/log": self.api_control_log,
            "/api/activity": self.api_activity,
            "/doom": self.page_doom,
            "/doom/doom.wasm": self.doom_wasm,
        }, mutating=False)

    do_HEAD = do_GET

    def do_POST(self):
        self.dispatch({
            "/api/mkdir": self.api_mkdir,
            "/api/rename": self.api_rename,
            "/api/move": self.api_move,
            "/api/delete": self.api_delete,
            "/api/login": self.api_login,
            "/api/logout": self.api_logout,
            "/api/logout-all": self.api_logout_all,
            "/api/control/run": self.api_control_run,
        }, mutating=True)

    def do_PUT(self):
        self.dispatch({"/api/upload": self.api_upload}, mutating=True)

    # ---- pages ------------------------------------------------------------ #
    def page_doom(self):
        """Easter egg. Its page may compile WebAssembly; the main app may not."""
        if not self.signed_in():
            self.send_response(HTTPStatus.FOUND)
            self.send_header("Location", "/")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if DOOM_PAGE is None:
            raise ApiError(HTTPStatus.NOT_FOUND, "DOOM isn't installed")
        self.page(DOOM_PAGE)

    def doom_wasm(self):
        if not os.path.isfile(DOOM_WASM):
            raise ApiError(HTTPStatus.NOT_FOUND, "DOOM isn't installed")
        size = os.path.getsize(DOOM_WASM)
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "application/wasm")
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "private, max-age=86400")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(DOOM_WASM, "rb") as f:
            shutil.copyfileobj(f, self.wfile, CHUNK)

    def page(self, which=None):
        body, csp = which or PAGE
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Security-Policy", csp)
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    # ---- read APIs -------------------------------------------------------- #
    # ---- auth APIs -------------------------------------------------------- #
    def api_session(self):
        info = {"signed_in": self.signed_in(), "configured": AUTH.configured(), "version": VERSION,
                "tailscale_user": self.ts_login(), "https": self.is_https()}
        if info["signed_in"]:
            info.update(ready=storage_ready(), disk=disk_info() if storage_ready() else None,
                        hostname=socket.gethostname())
        self.send_json(info)

    def api_login(self):
        data = self.read_json()
        password = data.get("password")
        if not isinstance(password, str) or not password:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Enter your password")
        if len(password) > 1024:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Password too long")
        ip = self.real_ip()
        ok, message = AUTH.login(ip, password, self.ts_login())
        if not ok:
            status = HTTPStatus.TOO_MANY_REQUESTS if AUTH.locked_for(ip) else HTTPStatus.UNAUTHORIZED
            if not AUTH.configured() or message == Auth.DB_DOWN:
                status = HTTPStatus.SERVICE_UNAVAILABLE
            raise ApiError(status, message)
        remember = bool(data.get("remember"))
        try:
            token, ttl = AUTH.create_session(ip, remember, self.ts_login())
        except DbError:
            raise ApiError(HTTPStatus.SERVICE_UNAVAILABLE, Auth.DB_DOWN)
        self.send_json({"ok": True}, cookie=(token, ttl if remember else None))

    def api_logout(self):
        AUTH.end_session(self.session_token())
        self.send_json({"ok": True}, cookie=("", 0))

    def api_logout_all(self):
        n = AUTH.end_all()
        log.info("Signed out all %d session(s), requested from %s", n, self.real_ip())
        self.send_json({"ok": True, "ended": n}, cookie=("", 0))

    def api_activity(self):
        """Recent file changes and sign-ins, newest first.
        ?limit=1..500 (default 100)  &before=<next from the previous page>  &kind=file|login"""
        try:
            limit = max(1, min(500, int(self.q1("limit", "100") or 100)))
        except ValueError:
            raise ApiError(HTTPStatus.BAD_REQUEST, "limit must be a number")
        before_file = before_login = None
        before = self.q1("before")
        if before:
            m = re.fullmatch(r"(\d{1,19})\.(\d{1,19})", before)
            if not m:
                raise ApiError(HTTPStatus.BAD_REQUEST, "Bad 'before' value")
            before_file, before_login = int(m.group(1)), int(m.group(2))
        kind = self.q1("kind")
        if kind not in ("", "file", "login"):
            raise ApiError(HTTPStatus.BAD_REQUEST, "kind must be file or login")
        try:
            items, nxt = DB.activity(limit, before_file, before_login, (kind,) if kind else ("file", "login"))
        except DbError:
            raise ApiError(HTTPStatus.SERVICE_UNAVAILABLE, "The activity log is unavailable right now")
        self.send_json({"items": items, "next": "%d.%d" % nxt if nxt else None,
                        "retention_days": RETENTION_DAYS})

    def api_list(self):
        require_storage()
        real = resolve(self.q1("path"))
        if not os.path.isdir(real):
            raise ApiError(HTTPStatus.BAD_REQUEST, "That's a file, not a folder")
        entries = []
        with os.scandir(real) as it:
            for de in it:
                if is_hidden(real, de.name):
                    continue
                info = entry_info(real, de.name)
                if info:
                    entries.append(info)
        self.send_json({"path": rel_of(real), "entries": entries, "disk": disk_info()})

    def api_search(self):
        require_storage()
        base = resolve(self.q1("path"))
        q = self.q1("q").strip().lower()
        if not q:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Type something to search for")
        results, truncated = [], False
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = sorted(d for d in dirnames if not is_hidden(dirpath, d))
            for name in dirnames + sorted(filenames):
                if is_hidden(dirpath, name) or q not in name.lower():
                    continue
                info = entry_info(dirpath, name)
                if info:
                    info["dir"] = rel_of(dirpath)
                    results.append(info)
                    if len(results) >= SEARCH_LIMIT:
                        truncated = True
                        break
            if truncated:
                break
        self.send_json({"results": results, "truncated": truncated})

    def api_file(self):
        require_storage()
        real = resolve(self.q1("path"))
        if not os.path.isfile(real):
            raise ApiError(HTTPStatus.BAD_REQUEST, "That's a folder, not a file")
        size = os.path.getsize(real)
        ctype = mimetypes.guess_type(real)[0] or "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/json", "application/javascript"):
            ctype = ("text/plain" if ctype != "application/json" else ctype) + "; charset=utf-8"
        start, end, status = 0, size - 1, HTTPStatus.OK
        rng = self.headers.get("Range", "")
        if rng.startswith("bytes=") and size > 0:
            try:
                first = rng[6:].split(",")[0].strip()
                s, e = first.split("-", 1)
                if s == "":
                    start = max(0, size - int(e))
                else:
                    start = int(s)
                    end = min(int(e), size - 1) if e else size - 1
                if start > end or start >= size:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", "bytes */%d" % size)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                status = HTTPStatus.PARTIAL_CONTENT
            except ValueError:
                start, end, status = 0, size - 1, HTTPStatus.OK
        length = max(0, end - start + 1)
        name = os.path.basename(real)
        disp = "attachment" if self.q1("download") == "1" else "inline"
        if disp == "attachment" and start == 0 and self.command == "GET":
            self.audit("download", rel_of(real), nbytes=size)  # once per download, not per range request
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Disposition",
                         "%s; filename*=UTF-8''%s" % (disp, urllib.parse.quote(name)))
        # Uploaded SVG/XML can't run scripts inside the app. (PDF is exempt so
        # the browser's PDF viewer still works; HTML is already sent as plain text.)
        if ctype != "application/pdf":
            self.send_header("Content-Security-Policy", "sandbox")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "private, max-age=0, must-revalidate")
        if status == HTTPStatus.PARTIAL_CONTENT:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(real, "rb") as f:
            f.seek(start)
            remaining = length
            while remaining > 0:
                chunk = f.read(min(CHUNK, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)

    def api_zip(self):
        require_storage()
        q = self.query()
        base = resolve(q.get("path", [""])[0])
        items = q.get("item", [])
        if not os.path.isdir(base):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Not a folder")
        targets = [resolve(rel_of(base) + "/" + check_name(i)) for i in items] if items else [base]
        if len(targets) == 1:
            zipname = (os.path.basename(targets[0]) or "files") + ".zip"
        else:
            zipname = (os.path.basename(base) or "files") + ".zip"
        if self.command == "GET":
            self.audit("zip", rel_of(targets[0]) if len(targets) == 1 else rel_of(base))
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "application/zip")
        self.send_header("Content-Disposition",
                         "attachment; filename*=UTF-8''%s" % urllib.parse.quote(zipname))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        if self.command == "HEAD":
            return
        # Already-compressed media is the norm, so store without recompressing:
        # much faster on a Pi, and the zip size is about the same.
        with zipfile.ZipFile(_ZipOut(self.wfile), "w", zipfile.ZIP_STORED, allowZip64=True) as zf:
            for t in targets:
                top = os.path.dirname(t)
                if os.path.isfile(t):
                    zf.write(t, os.path.relpath(t, top))
                    continue
                for dirpath, dirnames, filenames in os.walk(t):
                    dirnames[:] = [d for d in dirnames if not is_hidden(dirpath, d)]
                    arc_dir = os.path.relpath(dirpath, top)
                    if not filenames and not dirnames:
                        zf.writestr(arc_dir.replace(os.sep, "/") + "/", b"")
                    for fn in filenames:
                        if is_hidden(dirpath, fn):
                            continue
                        full = os.path.join(dirpath, fn)
                        if os.path.isfile(full):
                            zf.write(full, os.path.join(arc_dir, fn))

    # ---- control APIs ----------------------------------------------------- #
    def api_control_status(self):
        code, out = ctl_call("status", self.real_ip(), timeout=20)
        try:
            st = json.loads(out)
        except ValueError:
            raise ApiError(HTTPStatus.BAD_GATEWAY, "Unexpected reply from the drive controls")
        self.send_json(st)

    def api_control_log(self):
        which = self.q1("which", "commands")
        code, out = ctl_call("applog" if which == "app" else "log", self.real_ip(), timeout=20)
        self.send_json({"text": out})

    def api_control_run(self):
        data = self.read_json()
        action = data.get("action")
        if action not in CTL_ACTIONS:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Unknown action")
        log.info("Control action '%s' requested from %s", action, self.real_ip())
        code, out = ctl_call(action, self.real_ip())
        self.send_json({"ok": code == 0, "code": code, "output": out})

    # ---- write APIs ------------------------------------------------------- #
    def api_upload(self):
        require_storage()
        folder = resolve(self.q1("path"))
        if not os.path.isdir(folder):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Upload target isn't a folder")
        relname = self.q1("name").replace("\\", "/")
        parts = [check_name(p) for p in relname.split("/") if p not in ("", ".")]
        if not parts:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Missing file name")
        mode = self.q1("mode", "rename")
        if mode not in ("rename", "overwrite"):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Bad mode")
        length = self.headers.get("Content-Length")
        if length is None:
            raise ApiError(HTTPStatus.LENGTH_REQUIRED, "Missing file size")
        length = int(length)
        if length > disk_info()["free"] - FREE_SPACE_MARGIN:
            raise ApiError(HTTPStatus.INSUFFICIENT_STORAGE, "Not enough free space on the storage drive")

        target_dir = folder
        for p in parts[:-1]:
            target_dir = os.path.join(target_dir, p)
            if os.path.lexists(target_dir) and not os.path.isdir(target_dir):
                raise ApiError(HTTPStatus.CONFLICT, "A file is in the way of folder '%s'" % p)
        target_dir = resolve(rel_of(folder) + "/" + "/".join(parts[:-1]), must_exist=False)
        os.makedirs(target_dir, exist_ok=True)
        dest = resolve(rel_of(target_dir) + "/" + parts[-1], must_exist=False)
        if os.path.isdir(dest):
            if mode == "overwrite":
                raise ApiError(HTTPStatus.CONFLICT, "A folder named '%s' already exists" % parts[-1])
            dest = unique_path(dest)
        elif os.path.lexists(dest) and mode == "rename":
            dest = unique_path(dest)

        tmp = os.path.join(target_dir, TMP_PREFIX + secrets.token_hex(8))
        ok = False
        try:
            with open(tmp, "wb") as f:
                remaining = length
                while remaining > 0:
                    chunk = self.rfile.read(min(CHUNK, remaining))
                    if not chunk:
                        raise ApiError(HTTPStatus.BAD_REQUEST, "Upload was interrupted")
                    f.write(chunk)
                    remaining -= len(chunk)
                f.flush()
                os.fsync(f.fileno())
            mtime = self.headers.get("X-Last-Modified")
            if mtime:
                try:
                    t = int(mtime) / 1000.0
                    os.utime(tmp, (t, t))
                except (ValueError, OverflowError, OSError):
                    pass
            if mode == "rename" and os.path.lexists(dest):
                dest = unique_path(dest)  # someone else took the name meanwhile
            os.replace(tmp, dest)
            ok = True
        finally:
            if not ok:
                self.close_connection = True
                try:
                    os.remove(tmp)
                except OSError:
                    pass
        self.audit("upload", rel_of(dest), nbytes=length)
        self.send_json({"ok": True, "name": os.path.basename(dest), "path": rel_of(dest)},
                       HTTPStatus.CREATED)

    def api_mkdir(self):
        require_storage()
        data = self.read_json()
        parent = resolve(data.get("path", ""))
        if not os.path.isdir(parent):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Not a folder")
        name = check_name(data.get("name"))
        dest = resolve(rel_of(parent) + "/" + name, must_exist=False)
        if os.path.lexists(dest):
            raise ApiError(HTTPStatus.CONFLICT, "'%s' already exists" % name)
        os.mkdir(dest)
        self.audit("mkdir", rel_of(dest))
        self.send_json({"ok": True, "path": rel_of(dest)}, HTTPStatus.CREATED)

    def api_rename(self):
        require_storage()
        data = self.read_json()
        src = resolve(data.get("path"), follow_last=False)
        if src == ROOT or not data.get("path", "").strip("/"):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Can't rename the top folder")
        name = check_name(data.get("name"))
        dest = resolve(rel_of(os.path.dirname(src)) + "/" + name, must_exist=False)
        if dest == src:
            return self.send_json({"ok": True, "path": rel_of(dest)})
        if os.path.lexists(dest) and os.path.normcase(dest) != os.path.normcase(src):
            raise ApiError(HTTPStatus.CONFLICT, "'%s' already exists here" % name)
        os.rename(src, dest)
        self.audit("rename", rel_of(src), rel_of(dest))
        self.send_json({"ok": True, "path": rel_of(dest)})

    def api_move(self):
        require_storage()
        data = self.read_json()
        dest_dir = resolve(data.get("dest", ""))
        if not os.path.isdir(dest_dir):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Destination isn't a folder")
        items = data.get("items") or []
        if not isinstance(items, list) or not items:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Nothing selected")
        srcs = [resolve(i, follow_last=False) for i in items]
        for src in srcs:
            if src == ROOT or os.path.realpath(src) == ROOT:
                raise ApiError(HTTPStatus.BAD_REQUEST, "Can't move the top folder")
            if dest_dir == src or dest_dir.startswith(src + os.sep):
                raise ApiError(HTTPStatus.BAD_REQUEST, "Can't move a folder into itself")
        moved = 0
        for src in srcs:
            if os.path.dirname(src) == dest_dir:
                continue
            dest = unique_path(os.path.join(dest_dir, os.path.basename(src)))
            shutil.move(src, dest)
            self.audit("move", rel_of(src), rel_of(dest))
            moved += 1
        self.send_json({"ok": True, "moved": moved})

    def api_delete(self):
        require_storage()
        data = self.read_json()
        items = data.get("items") or []
        if not isinstance(items, list) or not items:
            raise ApiError(HTTPStatus.BAD_REQUEST, "Nothing selected")
        srcs = [resolve(i, follow_last=False) for i in items]
        if any(s == ROOT or os.path.realpath(s) == ROOT for s in srcs):
            raise ApiError(HTTPStatus.BAD_REQUEST, "Can't delete the top folder")
        for src in srcs:
            if os.path.isdir(src) and not os.path.islink(src):
                shutil.rmtree(src)
            else:
                os.remove(src)
            self.audit("delete", rel_of(src))
        self.send_json({"ok": True, "deleted": len(srcs)})


PAGE = (b"", "")
DOOM_PAGE = None


def build_page(path=INDEX_HTML, wasm=False):
    """Load a page and build a CSP that allows only its own inline code."""
    with open(path, "rb") as f:
        body = f.read()
    text = body.decode("utf-8")

    def hashes(tag):
        out = []
        for m in re.finditer(r"<%s>(.*?)</%s>" % (tag, tag), text, re.S):
            digest = hashlib.sha256(m.group(1).encode("utf-8")).digest()
            out.append("'sha256-%s'" % base64.b64encode(digest).decode())
        return " ".join(out)

    csp = ("default-src 'none'; script-src %s%s; style-src %s; img-src 'self' data: blob:; "
           "media-src 'self'; frame-src 'self'; connect-src 'self'; font-src 'self'; "
           "base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
           % (hashes("script") or "'none'", " 'wasm-unsafe-eval'" if wasm else "",
              hashes("style") or "'none'"))
    return body, csp


def set_password_cli():
    """python3 server.py set-password : prompt twice, write the hash file."""
    if not sys.stdin.isatty():
        sys.exit("Run this in a terminal so the password can be typed privately.")
    print("Set the PiFiles password (at least %d characters)." % MIN_PASSWORD)
    while True:
        p1 = getpass.getpass("New password: ")
        if len(p1) < MIN_PASSWORD:
            print("Too short. Use at least %d characters; a few random words works well." % MIN_PASSWORD)
            continue
        p2 = getpass.getpass("Type it again: ")
        if p1 != p2:
            print("They didn't match, try again.")
            continue
        break
    rec = hash_password(p1)
    rec["set"] = int(time.time())
    folder = os.path.dirname(AUTH_FILE)
    os.makedirs(folder, exist_ok=True)
    tmp = AUTH_FILE + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640)
    with os.fdopen(fd, "w") as f:
        json.dump(rec, f)
    os.replace(tmp, AUTH_FILE)
    print("Password saved to %s" % AUTH_FILE)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def __init__(self, host, port):
        self.address_family = socket.AF_INET6 if ":" in host else socket.AF_INET
        super().__init__((host, port), Handler)

    def server_bind(self):
        if self.address_family == socket.AF_INET6:
            try:
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            except OSError:
                pass
        super().server_bind()


def main():
    global AUTH, DB, PAGE, DOOM_PAGE
    if len(sys.argv) > 1:
        if sys.argv[1] == "set-password":
            return set_password_cli()
        sys.exit("Usage: server.py [set-password]")
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s", stream=sys.stdout)
    for ext, typ in ((".md", "text/markdown"), (".webp", "image/webp"), (".heic", "image/heic"),
                     (".mkv", "video/x-matroska"), (".flac", "audio/flac"), (".m4a", "audio/mp4"),
                     (".opus", "audio/ogg")):
        mimetypes.add_type(typ, ext)
    if not os.path.isfile(INDEX_HTML):
        sys.exit("index.html not found next to server.py")
    PAGE = build_page()
    if os.path.isfile(DOOM_HTML):
        DOOM_PAGE = build_page(DOOM_HTML, wasm=True)
    DB = Db(DB_PATH)
    DB.open()          # on failure: logged, app keeps running, sign-in refused
    AUTH = Auth(DB)
    if not AUTH.configured():
        log.warning("No password set. Nobody can sign in until you run: sudo pifiles-passwd")
    if not storage_ready():
        log.warning("Storage %s is not mounted yet. The app will run and wait for it.", ROOT)
    threading.Thread(target=housekeeping, daemon=True).start()
    host = HOST
    try:
        httpd = Server(host, PORT)
    except OSError:
        if host == "::":  # IPv6 disabled on this Pi
            host = "0.0.0.0"
            httpd = Server(host, PORT)
        else:
            raise
    log.info("PiFiles %s serving %s on port %d", VERSION, ROOT, PORT)
    try:
        httpd.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()
