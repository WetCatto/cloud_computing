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
  PIFILES_STATE_DIR      where sign-in sessions are kept  (default /var/lib/pifiles)
  PIFILES_TRUST_PROXY    1 = trust Tailscale Serve headers from localhost (default 1)
  PIFILES_ALLOWED_USERS  Tailscale logins allowed through the proxy, comma-separated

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
import sys
import threading
import time
import urllib.parse
import zipfile
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0.0"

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
SESSION_FILE = os.path.join(STATE_DIR.split(":")[0], "sessions.json")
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


class Auth:
    """Password check, sessions and brute-force lockout."""

    def __init__(self):
        self.lock = threading.Lock()
        self.sessions = {}      # sha256(token) -> {"exp": ts, "ip": str, "created": ts}
        self.failures = {}      # ip -> [count, locked_until]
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
                with self.lock:
                    self.sessions.clear()
                    self._save_sessions()
        except (OSError, ValueError) as e:
            log.error("Can't read %s: %s", AUTH_FILE, e)
            self.record = None

    def configured(self):
        self.load_record()
        return self.record is not None

    # -- sessions --
    def load_sessions(self):
        try:
            with open(SESSION_FILE) as f:
                data = json.load(f)
            now = time.time()
            self.sessions = {k: v for k, v in data.items() if v.get("exp", 0) > now}
        except (OSError, ValueError):
            self.sessions = {}

    def _save_sessions(self):
        try:
            os.makedirs(os.path.dirname(SESSION_FILE), exist_ok=True)
            tmp = SESSION_FILE + ".tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(self.sessions, f)
            os.replace(tmp, SESSION_FILE)
        except OSError as e:
            log.warning("Couldn't save sessions (%s); sign-ins last until restart", e)

    def create_session(self, ip, remember):
        token = secrets.token_urlsafe(32)
        ttl = SESSION_LONG if remember else SESSION_SHORT
        with self.lock:
            now = time.time()
            self.sessions = {k: v for k, v in self.sessions.items() if v["exp"] > now}
            self.sessions[_token_id(token)] = {"exp": now + ttl, "ip": str(ip), "created": now}
            self._save_sessions()
        return token, ttl

    def check_session(self, token):
        if not token or not self.configured():
            return False
        with self.lock:
            s = self.sessions.get(_token_id(token))
            if not s:
                return False
            if s["exp"] <= time.time():
                del self.sessions[_token_id(token)]
                self._save_sessions()
                return False
            return True

    def end_session(self, token):
        with self.lock:
            if token and self.sessions.pop(_token_id(token), None) is not None:
                self._save_sessions()

    def end_all(self):
        with self.lock:
            n = len(self.sessions)
            self.sessions.clear()
            self._save_sessions()
        return n

    # -- brute-force protection --
    def locked_for(self, ip):
        with self.lock:
            f = self.failures.get(str(ip))
            if f and f[1] > time.time():
                return int(f[1] - time.time()) + 1
        return 0

    def note_failure(self, ip):
        with self.lock:
            f = self.failures.setdefault(str(ip), [0, 0])
            f[0] += 1
            if f[0] >= 5:
                # 1 min after 5 wrong tries, doubling each time, max 1 hour
                f[1] = time.time() + min(3600, 60 * 2 ** (f[0] - 5))
            return f[0]

    def note_success(self, ip):
        with self.lock:
            self.failures.pop(str(ip), None)

    def login(self, ip, password):
        """Returns (ok, message)."""
        if not self.configured():
            return False, "No password is set yet. On the Pi, run: sudo pifiles-passwd"
        wait = self.locked_for(ip)
        if wait:
            return False, "Too many wrong passwords. Try again in %s." % _human_wait(wait)
        if verify_password(password, self.record):
            self.note_success(ip)
            log.info("Sign-in OK from %s", ip)
            return True, ""
        n = self.note_failure(ip)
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
        ok, message = AUTH.login(ip, password)
        if not ok:
            status = HTTPStatus.TOO_MANY_REQUESTS if AUTH.locked_for(ip) else HTTPStatus.UNAUTHORIZED
            if not AUTH.configured():
                status = HTTPStatus.SERVICE_UNAVAILABLE
            raise ApiError(status, message)
        remember = bool(data.get("remember"))
        token, ttl = AUTH.create_session(ip, remember)
        self.send_json({"ok": True}, cookie=(token, ttl if remember else None))

    def api_logout(self):
        AUTH.end_session(self.session_token())
        self.send_json({"ok": True}, cookie=("", 0))

    def api_logout_all(self):
        n = AUTH.end_all()
        log.info("Signed out all %d session(s), requested from %s", n, self.real_ip())
        self.send_json({"ok": True, "ended": n}, cookie=("", 0))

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
    global AUTH, PAGE, DOOM_PAGE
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
    AUTH = Auth()
    if not AUTH.configured():
        log.warning("No password set. Nobody can sign in until you run: sudo pifiles-passwd")
    if not storage_ready():
        log.warning("Storage %s is not mounted yet. The app will run and wait for it.", ROOT)
    threading.Thread(target=cleanup_stale_uploads, daemon=True).start()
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
