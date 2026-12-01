#!/usr/bin/env bash
# =============================================================================
# setup-pifiles.sh
# Turn a Raspberry Pi 5 into a private file storage server with a web app.
#
#   - The USB flash drive holds ONLY your files.
#   - The app, its settings, password and logs live on the microSD card.
#   - Reach it from any network through Tailscale, then sign in with a password.
#
# What it does:
#   1. Updates the system and turns on automatic security updates
#   2. Formats the flash drive as ext4 (or keeps existing data with --keep-data)
#   3. Mounts it by UUID with noatime,nofail
#   4. Installs Tailscale and logs in (removes any old Taildrive share)
#   5. Installs the PiFiles web app as a locked-down background service,
#      plus pifiles-ctl (menu + command log) and auto-mount when plugged in
#   6. Sets your PiFiles password
#   7. Puts PiFiles behind a reverse proxy (Tailscale Serve): HTTPS address,
#      app reachable ONLY through the proxy, only your Tailscale account allowed
#   8. (Optional) Sets up a nightly backup to another drive
#
# Run as your NORMAL user (not root). It asks for sudo when needed.
# Safe to re-run: add --keep-data so the drive isn't reformatted.
# =============================================================================

set -euo pipefail

# ---------- defaults ----------
DEVICE=""
MOUNT_POINT="/srv/files"
PORT="8000"
BACKUP_DIR=""
KEEP_DATA=0
NO_HTTPS=0
FS_LABEL="pifiles"
ME="$(id -un)"
APP_DIR="/opt/pifiles"
CONF_DIR="/etc/pifiles"

# ---------- helpers ----------
c_bold=$'\e[1m'; c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_off=$'\e[0m'
step()    { printf '\n%s==> %s%s\n' "$c_bold" "$*" "$c_off"; }
info()    { printf '    %s\n' "$*"; }
ok()      { printf '    %s✓ %s%s\n' "$c_grn" "$*" "$c_off"; }
warn()    { printf '    %s! %s%s\n' "$c_yel" "$*" "$c_off"; }
die()     { printf '\n%sERROR: %s%s\n' "$c_red" "$*" "$c_off" >&2; exit 1; }
confirm() { local r; read -r -p "    $1 [y/N] " r </dev/tty; [[ $r =~ ^[Yy]$ ]]; }

usage() {
  cat <<EOF
Usage: $0 --device /dev/sdX [options]

Required:
  --device PATH       The flash drive as a whole disk, e.g. /dev/sda (check with: lsblk)

Options:
  --mount PATH        Where to mount the drive            (default: $MOUNT_POINT)
  --port N            Web app port                        (default: $PORT)
  --backup-dir PATH   Nightly backup destination on ANOTHER drive (optional)
  --keep-data         Don't format; reuse the existing ext4 partition on the drive
  --no-https          Skip the HTTPS reverse proxy (plain http://NAME:PORT over Tailscale)
  -h, --help          Show this help

Examples:
  $0 --device /dev/sda
  $0 --device /dev/sda --keep-data                      # re-run / update the app
  $0 --device /dev/sda --keep-data --backup-dir /mnt/backup
EOF
  exit "${1:-0}"
}

ts_running() {
  local s re='"BackendState": *"Running"'
  s="$(tailscale status --json 2>/dev/null)" || return 1
  [[ $s =~ $re ]]
}

set_conf() {  # set_conf KEY VALUE  (in /etc/pifiles/pifiles.conf)
  sudo sed -i "s|^$1=.*|$1=$2|" "$CONF_DIR/pifiles.conf"
}

ts_json() {  # ts_json PYTHON_EXPR  (d = parsed `tailscale status --json`)
  tailscale status --json 2>/dev/null | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null || true
}

first_partition() {
  lsblk -lnpo NAME,TYPE "$1" | awk '$2=="part" {print $1; exit}'
}

# ---------- parse arguments ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)     DEVICE="${2:-}"; shift 2 ;;
    --mount)      MOUNT_POINT="${2:-}"; shift 2 ;;
    --port)       PORT="${2:-}"; shift 2 ;;
    --backup-dir) BACKUP_DIR="${2:-}"; shift 2 ;;
    --keep-data)  KEEP_DATA=1; shift ;;
    --no-https)   NO_HTTPS=1; shift ;;
    -h|--help)    usage 0 ;;
    *)            echo "Unknown option: $1"; usage 1 ;;
  esac
done

# =============================================================================
step "Pre-flight checks"
# =============================================================================
[[ $EUID -ne 0 ]] || die "Run this as your normal user, not with sudo. It will ask for sudo itself."
[[ -n $DEVICE ]]  || { echo "Missing --device."; echo; lsblk -o NAME,SIZE,MODEL,TYPE,MOUNTPOINTS; echo; usage 1; }
[[ $PORT =~ ^[0-9]+$ && $PORT -ge 1024 && $PORT -le 65535 ]] || die "--port must be a number from 1024 to 65535"
[[ $MOUNT_POINT == /* && $MOUNT_POINT != "/" ]] || die "--mount must be an absolute path other than /"
MOUNT_POINT="${MOUNT_POINT%/}"
[[ $MOUNT_POINT != /home/* && $MOUNT_POINT != /root* ]] || die "Please mount outside /home (e.g. /srv/files)."

model="$(tr -d '\0' </proc/device-tree/model 2>/dev/null || true)"
if [[ $model == *"Raspberry Pi 5"* ]]; then ok "$model"; else warn "This doesn't look like a Raspberry Pi 5 (${model:-unknown}). Continuing anyway."; fi
if [[ "$(uname -m)" == "aarch64" ]]; then ok "64-bit OS"; else warn "Not a 64-bit OS. 64-bit Raspberry Pi OS is recommended."; fi
command -v systemctl >/dev/null || die "systemd is required."

[[ -b $DEVICE ]] || die "$DEVICE is not a block device. Run 'lsblk' to find your flash drive."
[[ "$(lsblk -dno TYPE "$DEVICE")" == "disk" ]] || die "$DEVICE is a partition. Pass the whole disk, e.g. /dev/sda (not /dev/sda1)."

# Refuse to touch the disk the system runs from.
for mp in / /boot/firmware /boot; do
  src="$(findmnt -no SOURCE "$mp" 2>/dev/null)" || continue
  pk="$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true)"
  if [[ "/dev/$pk" == "$DEVICE" || "$src" == "$DEVICE" ]]; then
    die "$DEVICE holds your system ($mp is on it). Refusing. Pick your flash drive instead."
  fi
done

if mountpoint -q "$MOUNT_POINT"; then
  mp_src="$(findmnt -no SOURCE "$MOUNT_POINT")"
  mp_disk="/dev/$(lsblk -no PKNAME "$mp_src" 2>/dev/null | head -n1 || true)"
  [[ $mp_disk == "$DEVICE" ]] || die "$MOUNT_POINT already has $mp_src mounted on it. Choose another --mount."
fi

info "Target drive:"
lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL,MOUNTPOINTS "$DEVICE" | sed 's/^/      /'
ok "Checks passed"

info "Asking for sudo once (kept alive while the script runs)..."
sudo -v
( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &
SUDO_KEEPALIVE=$!
trap 'kill "$SUDO_KEEPALIVE" 2>/dev/null || true' EXIT

# =============================================================================
step "1/8  System update and automatic security updates"
# =============================================================================
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y python3 parted e2fsprogs rsync curl psmisc unattended-upgrades
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
  | sudo tee /etc/apt/apt.conf.d/20auto-upgrades >/dev/null
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || die "Python 3.9 or newer is required."
ok "System updated; security updates will install automatically"

# =============================================================================
step "2/8  Prepare the flash drive (storage only)"
# =============================================================================
if [[ $KEEP_DATA -eq 1 ]]; then
  PART="$(first_partition "$DEVICE")"
  [[ -n $PART ]] || die "--keep-data: no partition found on $DEVICE."
  fstype="$(sudo blkid -s TYPE -o value "$PART" || true)"
  [[ $fstype == "ext4" ]] || die "--keep-data needs an ext4 partition; $PART is '${fstype:-unformatted}'. Run without --keep-data to format."
  ok "Keeping existing data on $PART"
else
  warn "ALL DATA ON $DEVICE WILL BE ERASED."
  read -r -p "    Type the device name ($DEVICE) to confirm: " answer </dev/tty
  [[ $answer == "$DEVICE" ]] || die "Cancelled. Nothing was changed on the drive."

  while read -r p; do
    sudo umount "$p" 2>/dev/null || true
  done < <(lsblk -lnpo NAME "$DEVICE" | tail -n +2)

  sudo wipefs -a "$DEVICE" >/dev/null
  sudo parted -s "$DEVICE" mklabel gpt mkpart "$FS_LABEL" ext4 0% 100%
  sudo partprobe "$DEVICE" 2>/dev/null || true
  sudo udevadm settle
  sleep 1
  PART="$(first_partition "$DEVICE")"
  [[ -n $PART ]] || die "Partition didn't appear on $DEVICE after partitioning. Unplug, replug and re-run."
  # -m 0: no space reserved for root. This drive is for your files only.
  sudo mkfs.ext4 -F -m 0 -L "$FS_LABEL" "$PART"
  ok "Formatted $PART as ext4 (label: $FS_LABEL)"
fi

# =============================================================================
step "3/8  Mount it at $MOUNT_POINT"
# =============================================================================
UUID="$(sudo blkid -s UUID -o value "$PART")"
[[ -n $UUID ]] || die "Couldn't read the UUID of $PART."
sudo mkdir -p "$MOUNT_POINT"

sudo cp /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d-%H%M%S)"
sudo awk -v mp="$MOUNT_POINT" -v u="UUID=$UUID" '$2 != mp && $1 != u' /etc/fstab \
  | sudo tee /etc/fstab.new >/dev/null
echo "UUID=$UUID  $MOUNT_POINT  ext4  defaults,noatime,nofail,x-systemd.device-timeout=10s  0  2" \
  | sudo tee -a /etc/fstab.new >/dev/null
sudo mv /etc/fstab.new /etc/fstab
sudo systemctl daemon-reload

mountpoint -q "$MOUNT_POINT" || sudo mount "$MOUNT_POINT"
mountpoint -q "$MOUNT_POINT" || die "Mount failed. Your old fstab is saved as /etc/fstab.bak.*"
sudo chown "$ME:$ME" "$MOUNT_POINT"
sudo find "$MOUNT_POINT" -mindepth 1 -maxdepth 1 ! -name lost+found -exec chown -R "$ME:$ME" {} +
ok "Mounted $PART at $MOUNT_POINT (owner: $ME)"

# =============================================================================
step "4/8  Tailscale"
# =============================================================================
if ! command -v tailscale >/dev/null 2>&1; then
  info "Installing Tailscale..."
  curl -fsSL https://tailscale.com/install.sh | sh
fi
sudo systemctl enable --now tailscaled
if ts_running; then
  ok "Already logged in to Tailscale"
else
  info "A login link will appear below. Open it on your laptop or phone and sign in"
  info "with the SAME account your other devices use. The script continues afterwards."
  sudo tailscale up
  ts_running || die "Tailscale isn't connected. Run 'sudo tailscale up' and re-run with --keep-data."
  ok "Logged in"
fi

# PiFiles replaces Taildrive: remove any old shares.
if shares="$(sudo tailscale drive list 2>/dev/null | awk 'NR>1 && NF {print $1}')" && [[ -n $shares ]]; then
  while read -r s; do
    sudo tailscale drive unshare "$s" && ok "Removed old Taildrive share '$s'"
  done <<<"$shares"
  info "You can also delete the Taildrive \"nodeAttrs\"/\"grants\" entries from your"
  info "Tailscale policy file later; PiFiles doesn't need them."
fi

# =============================================================================
step "5/8  Install the PiFiles web app (on the microSD)"
# =============================================================================
sudo systemctl stop pifiles 2>/dev/null || true
sudo install -d -m 755 -o root -g root "$APP_DIR"
sudo install -d -m 750 -o root -g "$ME" "$CONF_DIR"

sudo tee "$APP_DIR/server.py" >/dev/null <<'PIFILES_SERVER_EOF'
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
PIFILES_SERVER_EOF

sudo tee "$APP_DIR/index.html" >/dev/null <<'PIFILES_HTML_EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="light dark">
<meta name="theme-color" content="#f6f5f2" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#16171a" media="(prefers-color-scheme: dark)">
<meta name="referrer" content="no-referrer">
<title>PiFiles</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%23c8264f'/%3E%3Cpath d='M8 11.5A2.5 2.5 0 0 1 10.5 9h3.6l2 2h5.4a2.5 2.5 0 0 1 2.5 2.5v7a2.5 2.5 0 0 1-2.5 2.5h-11A2.5 2.5 0 0 1 8 20.5z' fill='white'/%3E%3C/svg%3E">
<style>
:root{
  --bg:#f6f5f2; --panel:#ffffff; --panel-2:#f1efea; --line:#e4e1da; --line-2:#d6d2c9;
  --text:#1d1c1a; --muted:#6c6862; --faint:#9a958d;
  --accent:#c8264f; --accent-2:#a81d41; --accent-soft:#fbe7ec; --on-accent:#fff;
  --sel:#fdf0f3; --danger:#c62f2f; --ok:#2f7d4f; --warn:#b26b00;
  --shadow:0 1px 2px rgba(20,18,14,.06),0 8px 24px rgba(20,18,14,.08);
  --radius:12px; --row:52px;
  --font:ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;
  --mono:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;
}
@media (prefers-color-scheme:dark){:root{
  --bg:#16171a; --panel:#1e1f23; --panel-2:#26282d; --line:#2e3036; --line-2:#3a3d44;
  --text:#ecebe8; --muted:#a3a19c; --faint:#75736e;
  --accent:#ff5f84; --accent-2:#ff7d9a; --accent-soft:#3a1f27; --on-accent:#1a0b10;
  --sel:#2b2026; --danger:#ff6b6b; --ok:#5fcf8c; --warn:#f0b04a;
  --shadow:0 1px 2px rgba(0,0,0,.3),0 10px 30px rgba(0,0,0,.35);
}}
*{box-sizing:border-box}
html,body{margin:0;height:100%}
body{background:var(--bg);color:var(--text);font:15px/1.4 var(--font);-webkit-font-smoothing:antialiased;-webkit-tap-highlight-color:transparent}
button,input,select{font:inherit;color:inherit}
button{cursor:pointer}
a{color:inherit;text-decoration:none}
.hidden,[hidden]{display:none!important}
svg{width:18px;height:18px;flex:none;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}

/* buttons */
.btn{display:inline-flex;align-items:center;gap:7px;height:36px;padding:0 13px;border-radius:9px;border:1px solid var(--line-2);background:var(--panel);font-weight:550;font-size:14px;white-space:nowrap;transition:background .12s,border-color .12s}
.btn:hover{background:var(--panel-2)}
.btn:disabled{opacity:.45;cursor:default}
.btn.primary{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}
.btn.primary:hover{background:var(--accent-2);border-color:var(--accent-2)}
.btn.danger{color:var(--danger)}
.btn.ghost{border-color:transparent;background:transparent}
.btn.ghost:hover{background:var(--panel-2)}
.icon-btn{display:inline-grid;place-items:center;width:36px;height:36px;border-radius:9px;border:0;background:transparent;color:var(--muted)}
.icon-btn:hover{background:var(--panel-2);color:var(--text)}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}

/* sign-in */
.login{min-height:100%;display:grid;place-items:center;padding:24px}
.login-card{width:100%;max-width:360px;background:var(--panel);border:1px solid var(--line);border-radius:18px;box-shadow:var(--shadow);padding:30px 26px 24px}
.login-card .logo{width:44px;height:44px;border-radius:12px;background:var(--accent);display:grid;place-items:center;color:#fff;margin-bottom:18px}
.login-card .logo svg{width:24px;height:24px;stroke-width:2}
.login-card h1{font-size:21px;margin:0 0 4px;letter-spacing:-.01em}
.login-card p{margin:0 0 20px;color:var(--muted);font-size:14px}
.field{display:block;width:100%;height:44px;padding:0 13px;border-radius:10px;border:1px solid var(--line-2);background:var(--bg);font-size:16px}
.field:focus{outline:none;border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-soft)}
.check{display:flex;align-items:center;gap:9px;margin:14px 0 18px;color:var(--muted);font-size:14px;user-select:none}
.check input{width:17px;height:17px;accent-color:var(--accent)}
.login-card .btn{width:100%;height:44px;justify-content:center;font-size:15px}
.login-err{min-height:20px;margin-top:12px;color:var(--danger);font-size:13.5px}
.login-foot{margin-top:16px;color:var(--faint);font-size:12.5px;display:flex;gap:6px;align-items:center}
.login-foot svg{width:14px;height:14px}

/* layout */
.app{max-width:1100px;margin:0 auto;padding:0 20px 140px}
.top{display:flex;align-items:center;gap:16px;padding:16px 0 12px;position:sticky;top:0;z-index:5;background:var(--bg)}
.brand{display:flex;align-items:center;gap:10px;font-weight:700;font-size:17px;letter-spacing:-.01em}
.brand .mark{width:30px;height:30px;border-radius:9px;background:var(--accent);display:grid;place-items:center;color:#fff}
.brand .mark svg{width:17px;height:17px;stroke-width:2}
.search{flex:1;max-width:420px;margin-left:auto;position:relative}
.search svg{position:absolute;left:11px;top:50%;transform:translateY(-50%);color:var(--faint);width:16px;height:16px}
.search input{width:100%;height:38px;border-radius:10px;border:1px solid var(--line);background:var(--panel);padding:0 12px 0 34px}
.search input:focus{outline:none;border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-soft)}
.meter{width:150px;font-size:12px;color:var(--muted)}
.meter .bar{height:5px;border-radius:9px;background:var(--line);overflow:hidden;margin-bottom:5px}
.meter .bar span{display:block;height:100%;background:var(--accent);border-radius:9px;width:0;transition:width .3s}
.meter.full .bar span{background:var(--danger)}
.banner{margin:4px 0 12px;padding:12px 14px;border-radius:10px;background:var(--accent-soft);color:var(--text);font-size:14px;display:flex;gap:10px;align-items:flex-start}
.banner svg{color:var(--accent);margin-top:1px}

.crumbs{display:flex;align-items:center;flex-wrap:wrap;gap:2px;font-size:15px;padding:6px 0 10px;min-height:44px}
.crumb{padding:5px 8px;border-radius:7px;color:var(--muted);display:inline-flex;align-items:center;gap:6px;max-width:260px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
a.crumb:hover{background:var(--panel-2);color:var(--text)}
.crumb.cur{color:var(--text);font-weight:600}
.crumb svg{width:16px;height:16px}
.sep{color:var(--faint);padding:0 1px}

.toolbar{display:flex;align-items:center;gap:8px;flex-wrap:wrap;padding-bottom:12px;min-height:48px}
.toolbar .grow{flex:1}
.toolbar-group{display:contents}
.selbar{display:flex;align-items:center;gap:6px;flex-wrap:wrap;background:var(--panel);border:1px solid var(--line);border-radius:11px;padding:4px 4px 4px 12px}
.selbar .count{font-weight:600;font-size:14px;margin-right:4px}

/* list */
.list{background:var(--panel);border:1px solid var(--line);border-radius:var(--radius);overflow:hidden}
.row{display:grid;grid-template-columns:44px minmax(0,1fr) 96px 150px 44px;align-items:center;min-height:var(--row);border-top:1px solid var(--line)}
.row:first-child{border-top:0}
.row.head{min-height:40px;background:var(--panel-2);font-size:12.5px;color:var(--muted);font-weight:600;letter-spacing:.02em}
.row.head button{background:none;border:0;padding:0;font-weight:inherit;display:inline-flex;align-items:center;gap:4px;color:inherit;text-transform:uppercase;font-size:11.5px;letter-spacing:.06em}
.row.head button.on{color:var(--text)}
.row.head svg{width:13px;height:13px}
.row:not(.head):hover{background:var(--panel-2)}
.row.sel{background:var(--sel)}
.cb{display:grid;place-items:center;height:100%;cursor:pointer}
.cb input{width:17px;height:17px;accent-color:var(--accent);cursor:pointer}
.name{display:flex;align-items:center;gap:12px;min-width:0;height:100%;padding:6px 8px 6px 0;background:none;border:0;text-align:left}
.label{display:flex;flex-direction:column;min-width:0}
.label .n{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:500}
.label .sub{font-size:12.5px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.label .sub:empty{display:none}
.mobile-meta{display:none}
.size,.date{font-size:13.5px;color:var(--muted);white-space:nowrap;font-variant-numeric:tabular-nums}
.size{text-align:right;padding-right:22px}
.row.head .size{display:flex;justify-content:flex-end}
.ficon{width:34px;height:34px;flex:none;border-radius:8px;display:grid;place-items:center;position:relative;background:var(--k-bg,var(--panel-2));color:var(--k,var(--muted))}
.ficon svg{width:19px;height:19px}
.ficon b{position:absolute;bottom:-3px;right:-5px;font-size:8.5px;font-weight:800;letter-spacing:.03em;background:var(--k,var(--muted));color:var(--panel);border-radius:4px;padding:1px 3px;line-height:1.2;max-width:34px;overflow:hidden}
.k-folder{--k:#c08a1e;--k-bg:#fbf1dc}.k-image{--k:#2f8a5b;--k-bg:#e3f4ea}.k-video{--k:#7a4fd0;--k-bg:#eee7fb}.k-audio{--k:#d06a1f;--k-bg:#fcebdd}.k-pdf{--k:#c93434;--k-bg:#fbe4e4}.k-archive{--k:#8a6d3b;--k-bg:#f2ebdf}.k-code{--k:#2d6fbf;--k-bg:#e2edf9}.k-doc{--k:#2f5fc4;--k-bg:#e4ebfb}.k-sheet{--k:#1f8a4c;--k-bg:#e0f3e8}.k-slides{--k:#c7591a;--k-bg:#fcebdc}.k-text{--k:#5d6470;--k-bg:#eceef1}
@media (prefers-color-scheme:dark){.k-folder{--k-bg:#3a2f18}.k-image{--k-bg:#1c3326}.k-video{--k-bg:#2a2140}.k-audio{--k-bg:#3a2617}.k-pdf{--k-bg:#3d1d1d}.k-archive{--k-bg:#352c1d}.k-code{--k-bg:#1a2a3d}.k-doc{--k-bg:#1b2540}.k-sheet{--k-bg:#17301f}.k-slides{--k-bg:#3a2516}.k-text{--k-bg:#2a2d33}
.k-folder{--k:#e5b04a}.k-image{--k:#5fcf8c}.k-video{--k:#a98bf0}.k-audio{--k:#f0994f}.k-pdf{--k:#ff7a7a}.k-archive{--k:#cfae78}.k-code{--k:#6aa6f0}.k-doc{--k:#7ea0f5}.k-sheet{--k:#5fcf8c}.k-slides{--k:#f09a5a}.k-text{--k:#a7adb8}}
.empty{padding:56px 20px;text-align:center;color:var(--muted)}
.empty svg{width:40px;height:40px;stroke-width:1.4;color:var(--faint);margin-bottom:10px}
.empty b{display:block;color:var(--text);font-size:16px;margin-bottom:4px}
.note{padding:10px 14px;font-size:13px;color:var(--muted);border-top:1px solid var(--line)}

/* menu */
.menu{position:fixed;z-index:30;min-width:190px;background:var(--panel);border:1px solid var(--line);border-radius:11px;box-shadow:var(--shadow);padding:5px}
.menu button{display:flex;width:100%;align-items:center;gap:10px;padding:8px 10px;border:0;background:none;border-radius:7px;text-align:left;font-size:14px}
.menu button:hover{background:var(--panel-2)}
.menu button.danger{color:var(--danger)}
.menu hr{border:0;border-top:1px solid var(--line);margin:5px 2px}
.menu .who{padding:8px 10px 6px;font-size:12.5px;color:var(--muted)}

/* drop overlay */
.drop{position:fixed;inset:0;z-index:40;background:color-mix(in srgb,var(--bg) 70%,transparent);backdrop-filter:blur(3px);display:grid;place-items:center;pointer-events:none}
.drop div{border:2px dashed var(--accent);border-radius:18px;padding:44px 56px;background:var(--panel);font-size:17px;text-align:center;box-shadow:var(--shadow)}
.drop svg{width:36px;height:36px;color:var(--accent);display:block;margin:0 auto 10px}

/* uploads panel */
.uploads{position:fixed;right:20px;bottom:20px;z-index:20;width:min(380px,calc(100vw - 24px));background:var(--panel);border:1px solid var(--line);border-radius:14px;box-shadow:var(--shadow);overflow:hidden}
.up-head{display:flex;align-items:center;gap:6px;padding:10px 8px 10px 14px}
.up-title{flex:1;border:0;background:none;text-align:left;font-weight:600;font-size:14px;padding:0}
.up-title small{display:block;font-weight:400;color:var(--muted);font-size:12.5px}
.up-bar{height:3px;background:var(--line)}
.up-bar span{display:block;height:100%;width:0;background:var(--accent);transition:width .2s}
.up-list{list-style:none;margin:0;padding:4px 0;max-height:260px;overflow:auto}
.uploads.collapsed .up-list{display:none}
.up-item{display:grid;grid-template-columns:minmax(0,1fr) auto;gap:2px 10px;padding:7px 14px;font-size:13px}
.up-item .nm{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.up-item .st{color:var(--muted);font-variant-numeric:tabular-nums}
.up-item.done .st{color:var(--ok)}
.up-item.failed .st,.up-item.failed .err{color:var(--danger)}
.up-item .err{grid-column:1/-1;font-size:12px}
.up-item .mini{grid-column:1/-1;height:3px;background:var(--line);border-radius:3px;overflow:hidden}
.up-item .mini span{display:block;height:100%;width:0;background:var(--accent)}
.up-item.done .mini,.up-item.failed .mini,.up-item.cancelled .mini,.up-item.queued .mini{display:none}

/* dialogs */
dialog{border:1px solid var(--line);border-radius:16px;background:var(--panel);color:var(--text);box-shadow:var(--shadow);padding:0;width:min(440px,calc(100vw - 24px))}
dialog::backdrop{background:rgba(10,10,12,.45);backdrop-filter:blur(2px)}
.dlg{padding:22px 22px 18px}
.dlg h2{font-size:17px;margin:0 0 6px}
.dlg p{margin:0 0 14px;color:var(--muted);font-size:14px}
.dlg .field{margin:4px 0 4px}
.btns{display:flex;justify-content:flex-end;gap:8px;margin-top:18px;flex-wrap:wrap}
.picker{border:1px solid var(--line);border-radius:10px;max-height:300px;overflow:auto;margin-top:6px}
.pick{display:flex;width:100%;align-items:center;gap:10px;padding:10px 12px;border:0;border-top:1px solid var(--line);background:none;text-align:left}
.pick:first-child{border-top:0}
.pick:hover{background:var(--panel-2)}
.pick svg{color:#c08a1e}
.muted{color:var(--muted);padding:14px;font-size:14px}
.crumbs.small{font-size:13.5px;min-height:0;padding:0}
.crumbs.small .crumb{cursor:pointer;border:0;background:none}

/* preview */
#preview{width:min(1100px,calc(100vw - 24px));height:min(860px,calc(100vh - 24px));max-width:none;max-height:none}
#preview[open]{display:flex;flex-direction:column}
.pv-head{display:flex;align-items:center;gap:8px;padding:10px 10px 10px 16px;border-bottom:1px solid var(--line)}
.pv-head .t{flex:1;min-width:0;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.pv-head small{color:var(--muted);font-weight:400;margin-left:8px}
.pv-body{flex:1;min-height:0;display:grid;place-items:center;position:relative;background:var(--panel-2)}
.pv-body img,.pv-body video{max-width:100%;max-height:100%;object-fit:contain;display:block}
.pv-body iframe{width:100%;height:100%;border:0;background:#fff}
.pv-body audio{width:min(480px,90%)}
.pv-body pre{margin:0;align-self:stretch;justify-self:stretch;overflow:auto;padding:18px;font:13px/1.55 var(--mono);white-space:pre-wrap;word-break:break-word;background:var(--panel)}
.pv-nav{position:absolute;top:50%;transform:translateY(-50%);width:42px;height:42px;border-radius:50%;border:1px solid var(--line);background:var(--panel);display:grid;place-items:center;box-shadow:var(--shadow);z-index:2}
.pv-nav.prev{left:12px}.pv-nav.next{right:12px}

/* drive & server panel */
#control{width:min(1040px,calc(100vw - 24px));height:min(780px,calc(100vh - 24px));max-width:none;max-height:none}
#control[open]{display:flex;flex-direction:column}
.cp-body{flex:1;min-height:0;display:grid;grid-template-columns:minmax(0,380px) minmax(0,1fr)}
.cp-side{padding:16px;overflow:auto;border-right:1px solid var(--line);display:flex;flex-direction:column;gap:12px;background:var(--bg)}
.card{border:1px solid var(--line);border-radius:12px;padding:14px 14px 12px;background:var(--panel)}
.card h3{margin:0;font-size:14.5px;display:flex;align-items:center;gap:9px}
.card h3 svg{color:var(--muted)}
.pill{font-size:11.5px;padding:3px 9px;border-radius:99px;background:var(--panel-2);color:var(--muted);font-weight:650;margin-left:auto;white-space:nowrap}
.pill.on{background:#e3f4ea;color:#23704a}.pill.warn{background:#fdf0da;color:#94590a}.pill.bad{background:#fbe4e4;color:#b02a2a}
@media (prefers-color-scheme:dark){.pill.on{background:#17301f;color:#7fdca6}.pill.warn{background:#3a2c14;color:#f0c070}.pill.bad{background:#3d1d1d;color:#ff8f8f}}
.card .meta{font-size:13px;color:var(--muted);margin:8px 0 0;line-height:1.5}
.card .meta code{font:12px var(--mono);background:var(--panel-2);padding:1px 5px;border-radius:5px;color:var(--text)}
.card .bar{height:5px;border-radius:9px;background:var(--line);overflow:hidden;margin:8px 0 2px}
.card .bar span{display:block;height:100%;background:var(--accent)}
.card .btns{justify-content:flex-start;margin-top:12px}
.card .btn{height:34px}
.card.off{border-style:dashed}
.cp-log{display:flex;flex-direction:column;min-height:0;min-width:0}
.tabs{display:flex;gap:4px;padding:8px 10px;border-bottom:1px solid var(--line);align-items:center}
.tab{border:0;background:none;padding:6px 11px;border-radius:8px;font-weight:600;font-size:13.5px;color:var(--muted)}
.tab.on{background:var(--panel-2);color:var(--text)}
.live{margin-left:auto;font-size:12px;color:var(--muted);display:flex;align-items:center;gap:6px;padding-right:4px}
.live i{width:7px;height:7px;border-radius:50%;background:var(--ok);display:inline-block;animation:pulse 2s infinite}
@keyframes pulse{50%{opacity:.35}}
.logbox{flex:1;min-height:0;margin:0;overflow:auto;padding:12px 14px 18px;font:12.5px/1.6 var(--mono);white-space:pre-wrap;word-break:break-word;background:#121316;color:#cfcdc8}
.logbox .l-cmd{color:#7cc4ff}.logbox .l-ok{color:#7fdca6}.logbox .l-bad{color:#ff8f8f}.logbox .l-warn{color:#f0c070}
.logbox .l-head{color:#fff;font-weight:700}.logbox .l-out{color:#8d8b86}.logbox .l-ts{color:#5d5c58}
.cp-done{flex:1;display:grid;place-items:center;padding:30px;text-align:center}
.cp-done div{max-width:440px}
.cp-done svg{width:40px;height:40px;color:var(--accent);margin-bottom:10px}
.cp-done code{display:inline-block;font:13px var(--mono);background:var(--panel-2);padding:4px 8px;border-radius:6px;margin:6px 0}
.meter{cursor:pointer;border-radius:8px}

/* activity */
#activity{width:min(1040px,calc(100vw - 24px));height:min(780px,calc(100vh - 24px));max-width:none;max-height:none}
#activity[open]{display:flex;flex-direction:column}
.act-body{flex:1;min-height:0;overflow:auto}
.act-table{width:100%;border-collapse:collapse;font-size:13.5px}
.act-table th{position:sticky;top:0;background:var(--panel);text-align:left;font-weight:600;color:var(--muted);font-size:12px;padding:9px 12px;border-bottom:1px solid var(--line);z-index:1}
.act-table td{padding:9px 12px;border-bottom:1px solid var(--line);vertical-align:top}
.act-table td.when{white-space:nowrap;color:var(--muted)}
.act-table td.what{white-space:nowrap}
.act-table td.path{word-break:break-word;font:12.5px var(--mono)}
.act-table td.path .to{color:var(--muted)}
.act-table td.who{color:var(--muted);font-size:12.5px;word-break:break-all}
.act-table .pill{margin-left:0}
.act-more{display:flex;justify-content:center;padding:14px}
.act-empty{padding:40px 16px;text-align:center;color:var(--muted)}
.banner .btn{margin-left:auto;height:30px}

/* toasts */
#toasts{position:fixed;left:50%;bottom:22px;transform:translateX(-50%);z-index:50;display:flex;flex-direction:column;gap:8px;align-items:center;pointer-events:none}
.toast{background:var(--text);color:var(--bg);padding:10px 16px;border-radius:10px;font-size:14px;box-shadow:var(--shadow);max-width:min(520px,calc(100vw - 32px));transition:opacity .25s,transform .25s}
.toast.error{background:var(--danger);color:#fff}
.toast.out{opacity:0;transform:translateY(6px)}

@media (max-width:720px){
  .app{padding:0 12px 140px}
  .top{flex-wrap:wrap;gap:10px;padding:12px 0 8px}
  .search{order:3;flex-basis:100%;max-width:none}
  .meter{width:110px;margin-left:auto}
  .row{grid-template-columns:42px minmax(0,1fr) 42px}
  .row .size,.row .date{display:none}
  .mobile-meta{display:inline}
  .label .sub:empty{display:block}
  .hide-sm{display:none}
  .uploads{right:12px;bottom:12px}
  #preview,#control,#activity{width:100vw;height:100vh;height:100dvh;border-radius:0;border:0}
  .act-table thead{display:none}
  .act-table tr{display:grid;grid-template-columns:1fr auto;gap:2px 10px;padding:10px 12px;border-bottom:1px solid var(--line)}
  .act-table td{border:0;padding:0}
  .act-table td.what{grid-column:1;grid-row:1}
  .act-table td.when{grid-column:2;grid-row:1;text-align:right}
  .act-table td.path{grid-column:1 / -1}
  .act-table td.who.ip{grid-column:1}
  .act-table td.who.acct{grid-column:2;text-align:right}
  .act-table td.blank{display:none}
  .cp-body{display:block;overflow:auto}
  .cp-side{border-right:0;border-bottom:1px solid var(--line)}
  .cp-log .logbox{min-height:360px}
}
</style>
</head>
<body>

<!-- sign-in -->
<div id="login" class="login hidden">
  <form class="login-card" id="login-form" autocomplete="on">
    <div class="logo" id="login-logo"></div>
    <h1>PiFiles</h1>
    <p id="login-sub">Enter your password to open your files.</p>
    <input class="field" type="text" name="username" value="pifiles" autocomplete="username" hidden>
    <input class="field" id="password" type="password" name="password" autocomplete="current-password" placeholder="Password" required>
    <label class="check"><input type="checkbox" id="remember" checked> Keep me signed in on this device</label>
    <button class="btn primary" id="login-btn" type="submit">Sign in</button>
    <div class="login-err" id="login-err" role="alert"></div>
    <div class="login-foot" id="login-foot"></div>
  </form>
</div>

<!-- app -->
<div id="app" class="app hidden">
  <header class="top">
    <div class="brand"><span class="mark" id="brand-mark"></span>PiFiles</div>
    <label class="search"><span id="search-icon"></span><input id="search" type="search" placeholder="Search this folder" autocomplete="off" aria-label="Search files"></label>
    <div class="meter" id="meter" title=""><div class="bar"><span></span></div><small></small></div>
    <button class="icon-btn" id="account-btn" aria-label="Account"></button>
  </header>
  <div id="banner" class="banner hidden" role="status"></div>
  <nav class="crumbs" id="crumbs" aria-label="Folder path"></nav>
  <div class="toolbar">
    <div id="tools" class="toolbar-group">
      <button class="btn primary" id="btn-upload"></button>
      <button class="btn" id="btn-upload-dir"></button>
      <button class="btn" id="btn-mkdir"></button>
    </div>
    <div class="selbar hidden" id="selbar">
      <span class="count" id="sel-count"></span>
      <button class="btn ghost" data-act="download"></button>
      <button class="btn ghost" data-act="move"></button>
      <button class="btn ghost" data-act="rename"></button>
      <button class="btn ghost danger" data-act="delete"></button>
      <button class="icon-btn" data-act="clear" aria-label="Clear selection"></button>
    </div>
    <span class="grow"></span>
  </div>
  <main class="list" id="list" role="table" aria-label="Files">
    <div class="row head" role="row" id="head"></div>
    <div id="rows"></div>
    <div class="empty hidden" id="empty"></div>
    <div class="note hidden" id="note"></div>
  </main>
</div>

<div id="drop" class="drop hidden"><div id="drop-box"></div></div>

<section id="uploads" class="uploads hidden" aria-live="polite">
  <div class="up-head">
    <button class="up-title" id="up-title" aria-expanded="true"></button>
    <button class="btn ghost hidden" id="up-retry">Retry failed</button>
    <button class="btn ghost" id="up-cancel">Cancel</button>
    <button class="icon-btn" id="up-close" aria-label="Close uploads"></button>
  </div>
  <div class="up-bar"><span id="up-bar"></span></div>
  <ul class="up-list" id="up-list"></ul>
</section>

<dialog id="dlg"></dialog>
<dialog id="preview"></dialog>
<dialog id="control" aria-label="Drive and server"></dialog>
<dialog id="activity" aria-label="Activity"></dialog>
<div id="toasts"></div>
<input type="file" id="file-input" multiple hidden>
<input type="file" id="dir-input" webkitdirectory multiple hidden>

<script>
'use strict';
/* ------------------------------------------------------------------ *
 * Helpers
 * ------------------------------------------------------------------ */
const $ = (s, el = document) => el.querySelector(s);
const $$ = (s, el = document) => [...el.querySelectorAll(s)];
function h(tag, props, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(props || {})) {
    if (v == null || v === false) continue;
    if (k === 'class') el.className = v;
    else if (k === 'html') el.innerHTML = v;            // only ever used with built-in icons
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (k === 'dataset') Object.assign(el.dataset, v);
    else if (typeof v !== 'string' && k in el) el[k] = v;
    else el.setAttribute(k, v === true ? '' : v);
  }
  for (const kid of kids.flat()) {
    if (kid == null || kid === false) continue;
    el.append(kid.nodeType ? kid : document.createTextNode(String(kid)));
  }
  return el;
}
const P = d => `<svg viewBox="0 0 24 24" aria-hidden="true">${d}</svg>`;
const I = {
  folder: P('<path d="M3 7.5A2.5 2.5 0 0 1 5.5 5h3.6l2 2h7.4A2.5 2.5 0 0 1 21 9.5v8a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z"/>'),
  file: P('<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/>'),
  image: P('<rect x="3" y="4" width="18" height="16" rx="2"/><circle cx="9" cy="10" r="1.8"/><path d="m21 16-5-5-9 9"/>'),
  video: P('<rect x="3" y="5" width="13" height="14" rx="2"/><path d="m16 10 5-3v10l-5-3"/>'),
  audio: P('<path d="M9 18V6l11-2v12"/><circle cx="6.5" cy="18" r="2.5"/><circle cx="17.5" cy="16" r="2.5"/>'),
  archive: P('<rect x="3" y="4" width="18" height="5" rx="1.5"/><path d="M5 9v9a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V9M10 13h4"/>'),
  code: P('<path d="m8 8-4 4 4 4M16 8l4 4-4 4M13.5 5l-3 14"/>'),
  upload: P('<path d="M12 16V4M7 9l5-5 5 5"/><path d="M4 16v2.5A1.5 1.5 0 0 0 5.5 20h13a1.5 1.5 0 0 0 1.5-1.5V16"/>'),
  uploadDir: P('<path d="M3 7.5A2.5 2.5 0 0 1 5.5 5h3.6l2 2h7.4A2.5 2.5 0 0 1 21 9.5v8a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z"/><path d="M12 16.5v-6M9.5 13 12 10.5l2.5 2.5"/>'),
  plusDir: P('<path d="M3 7.5A2.5 2.5 0 0 1 5.5 5h3.6l2 2h7.4A2.5 2.5 0 0 1 21 9.5v8a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z"/><path d="M12 10.5v6M9 13.5h6"/>'),
  download: P('<path d="M12 4v12M7 11l5 5 5-5"/><path d="M4 16v2.5A1.5 1.5 0 0 0 5.5 20h13a1.5 1.5 0 0 0 1.5-1.5V16"/>'),
  move: P('<path d="M3 7.5A2.5 2.5 0 0 1 5.5 5h3.6l2 2h7.4A2.5 2.5 0 0 1 21 9.5v8a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z"/><path d="M9 13.5h6M12.5 11l2.5 2.5-2.5 2.5"/>'),
  rename: P('<path d="M4 20h4L19 9a2.1 2.1 0 0 0-3-3L5 17z"/><path d="m14 7 3 3"/>'),
  trash: P('<path d="M4 7h16M10 11v6M14 11v6M6 7l1 12a2 2 0 0 0 2 2h6a2 2 0 0 0 2-2l1-12M9 7V4.5A1.5 1.5 0 0 1 10.5 3h3A1.5 1.5 0 0 1 15 4.5V7"/>'),
  x: P('<path d="M6 6l12 12M18 6 6 18"/>'),
  dots: P('<circle cx="12" cy="5.5" r=".9"/><circle cx="12" cy="12" r=".9"/><circle cx="12" cy="18.5" r=".9"/>'),
  search: P('<circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/>'),
  home: P('<path d="M4 10.5 12 4l8 6.5V19a1 1 0 0 1-1 1h-4.5v-6h-5v6H5a1 1 0 0 1-1-1z"/>'),
  user: P('<circle cx="12" cy="8" r="4"/><path d="M4 20c1.5-3.5 4.5-5 8-5s6.5 1.5 8 5"/>'),
  lock: P('<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8 10.5V7.5a4 4 0 0 1 8 0v3"/>'),
  shield: P('<path d="M12 3 5 6v5c0 4.5 3 8.5 7 10 4-1.5 7-5.5 7-10V6z"/><path d="m9 12 2 2 4-4"/>'),
  open: P('<path d="M14 4h6v6M20 4l-9 9"/><path d="M18 14v4.5a1.5 1.5 0 0 1-1.5 1.5h-11A1.5 1.5 0 0 1 4 18.5v-11A1.5 1.5 0 0 1 5.5 6H10"/>'),
  left: P('<path d="m15 5-7 7 7 7"/>'), right: P('<path d="m9 5 7 7-7 7"/>'),
  up: P('<path d="m6 15 6-6 6 6"/>'), downArrow: P('<path d="m6 9 6 6 6-6"/>'),
  warn: P('<path d="M12 4 2.5 20h19z"/><path d="M12 10v4.5M12 17.5v.01"/>'),
  logout: P('<path d="M15 4h3.5A1.5 1.5 0 0 1 20 5.5v13a1.5 1.5 0 0 1-1.5 1.5H15M10 16l4-4-4-4M14 12H4"/>'),
  drive: P('<rect x="3" y="7" width="18" height="10" rx="2.5"/><path d="M7 12h.01M11 12h6"/>'),
  eject: P('<path d="M12 5 5 13h14z"/><path d="M5 18h14"/>'),
  power: P('<path d="M12 3v8"/><path d="M6.3 7.5a8 8 0 1 0 11.4 0"/>'),
  restart: P('<path d="M20 12a8 8 0 1 1-2.3-5.6"/><path d="M20 4v5h-5"/>'),
  plug: P('<path d="M9 3v5M15 3v5M7 8h10v3a5 5 0 0 1-10 0zM12 16v5"/>'),
  server: P('<rect x="4" y="4" width="16" height="7" rx="1.5"/><rect x="4" y="13" width="16" height="7" rx="1.5"/><path d="M8 7.5h.01M8 16.5h.01"/>'),
  backup: P('<path d="M4 12a8 8 0 1 0 2.3-5.6"/><path d="M4 4v5h5M12 8v4l3 2"/>'),
  activity: P('<path d="M3 12h4l3-8 4 16 3-8h4"/>'),
  devices: P('<rect x="2" y="5" width="14" height="10" rx="1.5"/><path d="M6 19h6M9 15v4"/><rect x="17" y="9" width="5" height="11" rx="1.2"/>'),
};
const ico = name => h('span', { html: I[name], class: 'i' }).firstChild;

const EXT = {
  image: 'jpg jpeg png gif webp svg bmp avif heic heif tif tiff ico',
  video: 'mp4 m4v mov webm mkv avi ogv 3gp wmv',
  audio: 'mp3 wav ogg oga m4a flac aac opus wma',
  pdf: 'pdf',
  archive: 'zip rar 7z tar gz tgz bz2 xz zst iso dmg',
  code: 'js ts jsx tsx py rb go rs c h cpp hpp cs java kt swift php sh bash zsh ps1 html htm css scss json yml yaml toml ini conf xml sql lua r dart vue',
  doc: 'doc docx odt rtf pages',
  sheet: 'xls xlsx ods numbers csv tsv',
  slides: 'ppt pptx odp key',
  text: 'txt md markdown log nfo srt vtt',
};
const KIND = {};
for (const [k, list] of Object.entries(EXT)) for (const e of list.split(' ')) KIND[e] = k;
const extOf = n => { const i = n.lastIndexOf('.'); return i > 0 ? n.slice(i + 1).toLowerCase() : ''; };
const kindOf = n => KIND[extOf(n)] || 'file';
const PREVIEW = {
  image: new Set('jpg jpeg png gif webp svg bmp avif ico'.split(' ')),
  video: new Set('mp4 m4v mov webm ogv'.split(' ')),
  audio: new Set('mp3 wav ogg oga m4a flac aac opus'.split(' ')),
  pdf: new Set(['pdf']),
  text: new Set((EXT.text + ' ' + EXT.code + ' csv tsv').split(' ')),
};
function previewKind(name) {
  const e = extOf(name);
  for (const [k, set] of Object.entries(PREVIEW)) if (set.has(e)) return k;
  return null;
}
function fileIcon(e) {
  if (e.type === 'dir') return h('span', { class: 'ficon k-folder', html: I.folder });
  const k = kindOf(e.name), ext = extOf(e.name);
  const glyph = { image: 'image', video: 'video', audio: 'audio', archive: 'archive', code: 'code' }[k] || 'file';
  const el = h('span', { class: 'ficon k-' + k, html: I[glyph] });
  if (ext && ext.length <= 4 && !['image', 'video', 'audio'].includes(k)) el.append(h('b', {}, ext.toUpperCase()));
  return el;
}
function fmtSize(b) {
  if (b == null) return '';
  if (b < 1024) return b + ' B';
  const u = ['KB', 'MB', 'GB', 'TB']; let i = -1;
  do { b /= 1024; i++; } while (b >= 1024 && i < u.length - 1);
  return (b >= 100 ? b.toFixed(0) : b >= 10 ? b.toFixed(1) : b.toFixed(2)).replace(/\.0+$/, '') + ' ' + u[i];
}
const dfToday = new Intl.DateTimeFormat(undefined, { hour: 'numeric', minute: '2-digit' });
const dfYear = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' });
const dfOld = new Intl.DateTimeFormat(undefined, { year: 'numeric', month: 'short', day: 'numeric' });
const dfFull = new Intl.DateTimeFormat(undefined, { dateStyle: 'medium', timeStyle: 'short' });
function fmtDate(ts) {
  const d = new Date(ts * 1000), now = new Date();
  if (d.toDateString() === now.toDateString()) return dfToday.format(d);
  if (d.getFullYear() === now.getFullYear()) return dfYear.format(d);
  return dfOld.format(d);
}
const join = (a, b) => [a, b].filter(Boolean).join('/');
const parentOf = p => p.split('/').slice(0, -1).join('/');
const baseOf = p => p.split('/').pop();
const qs = o => Object.entries(o).flatMap(([k, v]) => Array.isArray(v) ? v.map(x => [k, x]) : [[k, v]])
  .map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&');
const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });
const store = {
  get(k, d) { try { const v = localStorage.getItem('pifiles.' + k); return v == null ? d : JSON.parse(v); } catch { return d; } },
  set(k, v) { try { localStorage.setItem('pifiles.' + k, JSON.stringify(v)); } catch {} },
};

/* ------------------------------------------------------------------ *
 * API
 * ------------------------------------------------------------------ */
async function api(method, url, body) {
  const opt = { method, headers: { 'X-PiFiles': '1' }, credentials: 'same-origin' };
  if (body !== undefined) { opt.headers['Content-Type'] = 'application/json'; opt.body = JSON.stringify(body); }
  let r;
  try { r = await fetch(url, opt); }
  catch { throw Object.assign(new Error("Can't reach the Pi. Check that Tailscale is on."), { status: 0 }); }
  let data = null;
  try { data = await r.json(); } catch {}
  if (!r.ok) {
    if (r.status === 401 && !url.startsWith('/api/login')) showLogin('Your session ended. Please sign in again.');
    throw Object.assign(new Error((data && data.error) || `Error ${r.status}`), { status: r.status });
  }
  return data;
}
const fileUrl = (p, dl) => '/api/file?' + qs(dl ? { path: p, download: 1 } : { path: p });

/* ------------------------------------------------------------------ *
 * State
 * ------------------------------------------------------------------ */
const state = {
  path: '', entries: [], sel: new Set(), search: '', truncated: false,
  sort: store.get('sort', 'name'), dir: store.get('dir', 1),
  disk: null, ready: true, token: 0, signedIn: false, tsUser: '', https: false,
};
const byPath = p => state.entries.find(e => e.p === p);
function sorted(arr) {
  const k = state.sort, d = state.dir;
  return [...arr].sort((a, b) => {
    if (a.type !== b.type) return a.type === 'dir' ? -1 : 1;
    let r = k === 'size' ? a.size - b.size : k === 'mtime' ? a.mtime - b.mtime : 0;
    if (!r) r = collator.compare(a.name, b.name);
    return r * d;
  });
}

/* ------------------------------------------------------------------ *
 * Sign-in
 * ------------------------------------------------------------------ */
function showLogin(message) {
  state.signedIn = false;
  closeMenu();
  if ($('#dlg').open) $('#dlg').close();
  if ($('#preview').open) $('#preview').close();
  if ($('#control').open) $('#control').close();
  if ($('#activity').open) $('#activity').close();
  $('#app').classList.add('hidden');
  $('#login').classList.remove('hidden');
  $('#login-err').textContent = message || '';
  setTimeout(() => $('#password').focus(), 50);
}
function showApp() {
  state.signedIn = true;
  $('#login').classList.add('hidden');
  $('#app').classList.remove('hidden');
}
$('#login-logo').innerHTML = I.folder;
$('#login-foot').append(ico('shield'), 'Only devices on your Tailscale network can reach this page.');
$('#login-form').addEventListener('submit', async ev => {
  ev.preventDefault();
  const btn = $('#login-btn'), err = $('#login-err');
  btn.disabled = true; btn.textContent = 'Signing in…'; err.textContent = '';
  try {
    await api('POST', '/api/login', { password: $('#password').value, remember: $('#remember').checked });
    $('#password').value = '';
    showApp();
    state.path = pathFromHash();
    await refresh();
  } catch (e) {
    err.textContent = e.message;
    $('#password').select();
  } finally {
    btn.disabled = false; btn.textContent = 'Sign in';
  }
});
async function boot() {
  try {
    const s = await api('GET', '/api/session');
    if (!s.configured) {
      showLogin('No password is set yet. On the Pi, run: sudo pifiles-passwd');
      $('#login-btn').disabled = true;
      return;
    }
    state.tsUser = s.tailscale_user || ''; state.https = !!s.https;
    if (!s.signed_in) return showLogin();
    showApp();
    state.path = pathFromHash();
    refresh();
  } catch (e) {
    showLogin(e.message);
  }
}

/* ------------------------------------------------------------------ *
 * Routing
 * ------------------------------------------------------------------ */
function pathFromHash() {
  const raw = location.hash.replace(/^#\/?/, '');
  try { return raw.split('/').filter(Boolean).map(decodeURIComponent).join('/'); } catch { return ''; }
}
const hashOf = p => '#/' + p.split('/').filter(Boolean).map(encodeURIComponent).join('/');
function go(p) {
  if (pathFromHash() === p) { clearSearch(); state.sel.clear(); refresh(); }
  else location.hash = hashOf(p);
}
window.addEventListener('hashchange', () => {
  if (!state.signedIn) return;
  state.path = pathFromHash(); state.sel.clear(); clearSearch(); refresh();
});

/* ------------------------------------------------------------------ *
 * Loading and rendering
 * ------------------------------------------------------------------ */
async function refresh() {
  if (!state.signedIn) return;
  const my = ++state.token;
  try {
    if (state.search) {
      const d = await api('GET', '/api/search?' + qs({ path: state.path, q: state.search }));
      if (my !== state.token) return;
      state.entries = d.results.map(e => ({ ...e, p: join(e.dir, e.name) }));
      state.truncated = d.truncated;
    } else {
      const d = await api('GET', '/api/list?' + qs({ path: state.path }));
      if (my !== state.token) return;
      state.entries = d.entries.map(e => ({ ...e, p: join(state.path, e.name) }));
      state.disk = d.disk; state.truncated = false;
    }
    setReady(true);
  } catch (e) {
    if (my !== state.token || e.status === 401) return;
    if (e.status === 503) { setReady(false, e.message); state.entries = []; state.disk = null; }
    else if (e.status === 404 && state.path) { toast(e.message, 'error'); go(parentOf(state.path)); return; }
    else toast(e.message, 'error');
  }
  const live = new Set(state.entries.map(e => e.p));
  for (const p of [...state.sel]) if (!live.has(p)) state.sel.delete(p);
  render();
}
let readyPoll = null;
function setReady(ok, msg) {
  state.ready = ok;
  const b = $('#banner');
  b.classList.toggle('hidden', ok);
  if (!ok) b.replaceChildren(ico('warn'), h('span', {}, msg || 'The storage drive is not connected.'),
    h('button', { class: 'btn', onclick: openControl }, ico('drive'), 'Drive controls'));
  for (const id of ['btn-upload', 'btn-upload-dir', 'btn-mkdir']) $('#' + id).disabled = !ok;
  if (!ok && !readyPoll) readyPoll = setInterval(refresh, 5000);
  if (ok && readyPoll) { clearInterval(readyPoll); readyPoll = null; }
}
function render() {
  renderCrumbs(); renderMeter(); renderHead();
  const rows = $('#rows');
  const items = sorted(state.entries);
  rows.replaceChildren(...items.map(row));
  const empty = $('#empty');
  empty.classList.toggle('hidden', items.length > 0 || !state.ready);
  empty.replaceChildren(...(state.search
    ? [ico('search'), h('b', {}, 'No matches'), `Nothing named like “${state.search}” in this folder or below.`]
    : [ico('upload'), h('b', {}, 'This folder is empty'), matchMedia('(pointer:coarse)').matches ? 'Tap Upload to add files.' : 'Drop files here, or use Upload.']));
  const note = $('#note');
  note.classList.toggle('hidden', !state.truncated);
  note.textContent = state.truncated ? 'Showing the first 500 matches. Try a more specific search.' : '';
  renderSelection();
}
function renderCrumbs() {
  const parts = state.path ? state.path.split('/') : [];
  const kids = [h('a', { href: '#/', class: 'crumb' + (parts.length || state.search ? '' : ' cur') }, ico('home'), 'Files')];
  let acc = '';
  parts.forEach((p, i) => {
    acc = join(acc, p);
    kids.push(h('span', { class: 'sep' }, '/'), h('a', { href: hashOf(acc), class: 'crumb' + (i === parts.length - 1 && !state.search ? ' cur' : ''), title: p }, p));
  });
  if (state.search) kids.push(h('span', { class: 'sep' }, '›'), h('span', { class: 'crumb cur' }, `Results for “${state.search}”`));
  $('#crumbs').replaceChildren(...kids);
}
function renderMeter() {
  const m = $('#meter'), d = state.disk;
  if (!d) { m.classList.add('hidden'); return; }
  m.classList.remove('hidden');
  const used = d.total - d.free;
  const pct = d.total ? Math.min(100, (used / d.total) * 100) : 0;
  $('span', m).style.width = pct.toFixed(1) + '%';
  $('small', m).textContent = `${fmtSize(d.free)} free of ${fmtSize(d.total)}`;
  m.title = `${fmtSize(used)} used`;
  m.classList.toggle('full', pct > 90);
}
function renderHead() {
  const head = $('#head');
  const all = state.entries.length > 0 && state.sel.size === state.entries.length;
  const sortBtn = (key, label) => h('button', {
    class: state.sort === key ? 'on' : '', 'aria-label': 'Sort by ' + label,
    onclick: () => {
      if (state.sort === key) state.dir = -state.dir;
      else { state.sort = key; state.dir = key === 'name' ? 1 : -1; }
      store.set('sort', state.sort); store.set('dir', state.dir); render();
    },
  }, label, state.sort === key ? ico(state.dir > 0 ? 'up' : 'downArrow') : null);
  head.replaceChildren(
    h('label', { class: 'cb' }, h('input', {
      type: 'checkbox', checked: all, 'aria-label': 'Select all',
      indeterminate: state.sel.size > 0 && !all,
      onchange: ev => { state.sel = ev.target.checked ? new Set(state.entries.map(e => e.p)) : new Set(); render(); },
    })),
    h('span', {}, sortBtn('name', 'Name')),
    h('span', { class: 'size' }, sortBtn('size', 'Size')),
    h('span', { class: 'date' }, sortBtn('mtime', 'Modified')),
    h('span'),
  );
}
function row(e) {
  const meta = (e.type === 'dir' ? 'Folder' : fmtSize(e.size)) + ' · ' + fmtDate(e.mtime);
  return h('div', { class: 'row' + (state.sel.has(e.p) ? ' sel' : ''), role: 'row', dataset: { p: e.p } },
    h('label', { class: 'cb' }, h('input', {
      type: 'checkbox', checked: state.sel.has(e.p), 'aria-label': 'Select ' + e.name,
      onchange: ev => toggleSel(e.p, ev.target.checked),
    })),
    h('button', { class: 'name', title: e.name, onclick: () => openEntry(e) },
      fileIcon(e),
      h('span', { class: 'label' },
        h('span', { class: 'n' }, e.name),
        h('span', { class: 'sub' },
          state.search ? 'in /' + (e.dir || '') + ' ' : '',
          h('span', { class: 'mobile-meta' }, (state.search ? '· ' : '') + meta)))),
    h('span', { class: 'size' }, e.type === 'dir' ? '—' : fmtSize(e.size)),
    h('span', { class: 'date', title: dfFull.format(new Date(e.mtime * 1000)) }, fmtDate(e.mtime)),
    h('button', { class: 'icon-btn', 'aria-label': 'More actions for ' + e.name, html: I.dots,
      onclick: ev => { ev.stopPropagation(); rowMenu(e, ev.currentTarget); } }),
  );
}
function toggleSel(p, on) {
  if (on) state.sel.add(p); else state.sel.delete(p);
  const r = $$('#rows .row').find(x => x.dataset.p === p);
  if (r) r.classList.toggle('sel', on);
  renderHead(); renderSelection();
}
function renderSelection() {
  const n = state.sel.size;
  $('#selbar').classList.toggle('hidden', !n);
  $('#tools').classList.toggle('hidden', !!n);
  $('#sel-count').textContent = n + ' selected';
  $('#selbar [data-act="rename"]').disabled = n !== 1;
}
const selected = () => [...state.sel].map(byPath).filter(Boolean);

/* ------------------------------------------------------------------ *
 * Actions
 * ------------------------------------------------------------------ */
function openEntry(e) {
  if (e.type === 'dir') return go(e.p);
  if (previewKind(e.name)) return preview(e);
  download([e]);
}
function trigger(url) {
  const a = h('a', { href: url, download: '' });
  document.body.append(a); a.click(); a.remove();
}
function download(items) {
  if (!items.length) return;
  if (items.length === 1 && items[0].type === 'file') return trigger(fileUrl(items[0].p, true));
  const groups = new Map();
  for (const e of items) {
    const d = parentOf(e.p);
    if (!groups.has(d)) groups.set(d, []);
    groups.get(d).push(e.name);
  }
  let i = 0;
  for (const [d, names] of groups) setTimeout(() => trigger('/api/zip?' + qs({ path: d, item: names })), 400 * i++);
  toast('Preparing a zip download…');
}
async function renameEntry(e) {
  const name = await ask({ title: 'Rename', value: e.name, ok: 'Rename', selectStem: e.type === 'file' });
  if (!name || name === e.name) return;
  try { await api('POST', '/api/rename', { path: e.p, name }); toast('Renamed to “' + name + '”'); state.sel.clear(); refresh(); }
  catch (err) { toast(err.message, 'error'); }
}
async function deleteEntries(items) {
  if (!items.length) return;
  const what = items.length === 1 ? `“${items[0].name}”` : `${items.length} items`;
  const hasDir = items.some(e => e.type === 'dir');
  const ok = await confirmBox({
    title: `Delete ${what}?`,
    text: (hasDir ? 'Folders are deleted with everything inside them. ' : '') + "This can't be undone.",
    ok: 'Delete', danger: true,
  });
  if (!ok) return;
  try {
    await api('POST', '/api/delete', { items: items.map(e => e.p) });
    toast(`Deleted ${what}`); state.sel.clear(); refresh();
  } catch (err) { toast(err.message, 'error'); }
}
async function moveEntries(items) {
  if (!items.length) return;
  const exclude = new Set(items.filter(e => e.type === 'dir').map(e => e.p));
  const dest = await pickFolder(state.path, exclude, items.length === 1 ? `Move “${items[0].name}”` : `Move ${items.length} items`);
  if (dest == null) return;
  try {
    const r = await api('POST', '/api/move', { items: items.map(e => e.p), dest });
    toast(r.moved ? `Moved ${r.moved} item${r.moved > 1 ? 's' : ''} to /${dest}` : 'Already in that folder');
    state.sel.clear(); refresh();
  } catch (err) { toast(err.message, 'error'); }
}
async function newFolder() {
  const name = await ask({ title: 'New folder', value: 'New folder', ok: 'Create' });
  if (!name) return;
  try { await api('POST', '/api/mkdir', { path: state.path, name }); toast('Created “' + name + '”'); refresh(); }
  catch (err) { toast(err.message, 'error'); }
}

/* row menu */
let menuEl = null;
function closeMenu() { if (menuEl) { menuEl.remove(); menuEl = null; } }
function popMenu(anchor, items) {
  closeMenu();
  menuEl = h('div', { class: 'menu', role: 'menu' }, items.map(it => it === '-' ? h('hr') : it.el ? it.el :
    h('button', { role: 'menuitem', class: it.danger ? 'danger' : '', onclick: () => { closeMenu(); it.fn(); } }, ico(it.icon), it.label)));
  document.body.append(menuEl);
  const r = anchor.getBoundingClientRect(), m = menuEl.getBoundingClientRect();
  let top = r.bottom + 4, left = r.right - m.width;
  if (top + m.height > innerHeight - 8) top = Math.max(8, r.top - m.height - 4);
  menuEl.style.top = top + 'px'; menuEl.style.left = Math.max(8, left) + 'px';
  const first = $('button', menuEl); if (first) first.focus();
}
function rowMenu(e, anchor) {
  const pk = e.type === 'file' && previewKind(e.name);
  popMenu(anchor, [
    e.type === 'dir' ? { icon: 'folder', label: 'Open', fn: () => go(e.p) } : pk ? { icon: 'open', label: 'Preview', fn: () => preview(e) } : null,
    state.search ? { icon: 'folder', label: 'Show in folder', fn: () => go(parentOf(e.p)) } : null,
    { icon: 'download', label: e.type === 'dir' ? 'Download as zip' : 'Download', fn: () => download([e]) },
    { icon: 'rename', label: 'Rename', fn: () => renameEntry(e) },
    { icon: 'move', label: 'Move to…', fn: () => moveEntries([e]) },
    '-',
    { icon: 'trash', label: 'Delete', danger: true, fn: () => deleteEntries([e]) },
  ].filter(Boolean));
}
document.addEventListener('pointerdown', ev => { if (menuEl && !menuEl.contains(ev.target)) closeMenu(); });
window.addEventListener('resize', closeMenu);
window.addEventListener('scroll', closeMenu, true);

/* account menu */
$('#account-btn').innerHTML = I.user;
$('#account-btn').addEventListener('click', ev => {
  ev.stopPropagation();
  popMenu(ev.currentTarget, [
    { el: h('div', { class: 'who' }, state.tsUser ? 'Signed in · ' + state.tsUser : 'Signed in to PiFiles',
        h('br'), state.https ? 'Secure HTTPS connection' : 'Connected over Tailscale') },
    { icon: 'drive', label: 'Drive & server', fn: openControl },
    { icon: 'activity', label: 'Activity', fn: openActivity },
    '-',
    { icon: 'logout', label: 'Sign out', fn: signOut },
    { icon: 'devices', label: 'Sign out all devices', fn: signOutAll },
  ]);
});
async function signOut() {
  try { await api('POST', '/api/logout'); } catch {}
  showLogin('You signed out.');
}
async function signOutAll() {
  const ok = await confirmBox({ title: 'Sign out all devices?', text: 'Every browser that is signed in, including this one, will need the password again.', ok: 'Sign out all' });
  if (!ok) return;
  try { const r = await api('POST', '/api/logout-all'); showLogin(`Signed out ${r.ended} session${r.ended === 1 ? '' : 's'}.`); }
  catch (e) { toast(e.message, 'error'); }
}

/* ------------------------------------------------------------------ *
 * Dialogs
 * ------------------------------------------------------------------ */
function modal(build) {
  return new Promise(resolve => {
    const d = $('#dlg'); let done = false;
    const finish = v => { if (done) return; done = true; if (d.open) d.close(); resolve(v); };
    d.replaceChildren(build(finish));
    d.addEventListener('close', () => finish(null), { once: true });
    d.showModal();
    const f = $('[autofocus]', d) || $('input', d); if (f) f.focus();
  });
}
function ask({ title, text, value = '', ok = 'OK', selectStem }) {
  return modal(finish => {
    const inp = h('input', { class: 'field', type: 'text', value, autocomplete: 'off', spellcheck: 'false', 'aria-label': title });
    const form = h('form', { class: 'dlg', onsubmit: ev => { ev.preventDefault(); finish(inp.value.trim() || null); } },
      h('h2', {}, title), text ? h('p', {}, text) : null, inp,
      h('div', { class: 'btns' }, h('button', { type: 'button', class: 'btn', onclick: () => finish(null) }, 'Cancel'),
        h('button', { type: 'submit', class: 'btn primary' }, ok)));
    setTimeout(() => {
      inp.focus();
      const dot = value.lastIndexOf('.');
      if (selectStem && dot > 0) inp.setSelectionRange(0, dot); else inp.select();
    }, 0);
    return form;
  });
}
function confirmBox({ title, text, ok = 'OK', danger, choices }) {
  return modal(finish => h('form', { class: 'dlg', onsubmit: ev => { ev.preventDefault(); finish(ev.submitter ? ev.submitter.value : true); } },
    h('h2', {}, title), text ? h('p', {}, text) : null,
    h('div', { class: 'btns' },
      h('button', { type: 'button', class: 'btn', autofocus: danger ? true : null, onclick: () => finish(null) }, 'Cancel'),
      (choices || [{ label: ok, value: 'ok', cls: danger ? 'danger' : 'primary' }]).map(c =>
        h('button', { type: 'submit', class: 'btn ' + (c.cls || ''), value: c.value }, c.label)))));
}
function pickFolder(start, exclude, title) {
  return modal(finish => {
    let cur = start;
    const crumbs = h('div', { class: 'crumbs small' });
    const list = h('div', { class: 'picker' });
    const here = h('button', { type: 'button', class: 'btn primary', onclick: () => finish(cur) }, 'Move here');
    async function load(p) {
      cur = p;
      const parts = p ? p.split('/') : [];
      let acc = '';
      crumbs.replaceChildren(h('button', { type: 'button', class: 'crumb' + (parts.length ? '' : ' cur'), onclick: () => load('') }, ico('home'), 'Files'),
        ...parts.flatMap((x, i) => { acc = join(acc, x); const to = acc; return [h('span', { class: 'sep' }, '/'), h('button', { type: 'button', class: 'crumb' + (i === parts.length - 1 ? ' cur' : ''), onclick: () => load(to) }, x)]; }));
      list.replaceChildren(h('div', { class: 'muted' }, 'Loading…'));
      try {
        const r = await api('GET', '/api/list?' + qs({ path: p }));
        const dirs = r.entries.filter(e => e.type === 'dir' && !exclude.has(join(p, e.name))).sort((a, b) => collator.compare(a.name, b.name));
        list.replaceChildren(...(dirs.length ? dirs.map(e => h('button', { type: 'button', class: 'pick', onclick: () => load(join(p, e.name)) }, ico('folder'), e.name))
          : [h('div', { class: 'muted' }, 'No folders inside. You can move here.')]));
      } catch (e) { list.replaceChildren(h('div', { class: 'muted' }, e.message)); }
    }
    load(start);
    return h('div', { class: 'dlg' }, h('h2', {}, title), h('p', {}, 'Choose a folder, then select Move here.'), crumbs, list,
      h('div', { class: 'btns' }, h('button', { type: 'button', class: 'btn', onclick: () => finish(null) }, 'Cancel'), here));
  });
}

/* ------------------------------------------------------------------ *
 * Preview
 * ------------------------------------------------------------------ */
const pv = { list: [], i: 0 };
function preview(e) {
  pv.list = sorted(state.entries).filter(x => x.type === 'file' && previewKind(x.name));
  pv.i = Math.max(0, pv.list.findIndex(x => x.p === e.p));
  const d = $('#preview');
  if (!d.open) d.showModal();
  showPreview();
}
function showPreview() {
  const d = $('#preview'), e = pv.list[pv.i];
  if (!e) return d.close();
  const k = previewKind(e.name), url = fileUrl(e.p);
  let body;
  if (k === 'image') body = h('img', { src: url, alt: e.name });
  else if (k === 'video') body = h('video', { src: url, controls: true, autoplay: true, playsInline: true });
  else if (k === 'audio') body = h('audio', { src: url, controls: true, autoplay: true });
  else if (k === 'pdf') body = h('iframe', { src: url, title: e.name });
  else {
    body = h('pre', {}, 'Loading…');
    const LIMIT = 512 * 1024;
    fetch(url, { headers: e.size > LIMIT ? { Range: 'bytes=0-' + (LIMIT - 1) } : {} })
      .then(r => r.ok ? r.text() : Promise.reject(new Error('Error ' + r.status)))
      .then(t => { body.textContent = t + (e.size > LIMIT ? '\n\n… (showing the first 512 KB, download to see it all)' : ''); })
      .catch(err => { body.textContent = "Couldn't load this file: " + err.message; });
  }
  const many = pv.list.length > 1;
  d.replaceChildren(
    h('div', { class: 'pv-head' },
      h('div', { class: 't', title: e.name }, e.name, h('small', {}, fmtSize(e.size) + (many ? `  ·  ${pv.i + 1} of ${pv.list.length}` : ''))),
      h('button', { class: 'btn ghost', onclick: () => download([e]) }, ico('download'), h('span', { class: 'hide-sm' }, 'Download')),
      h('button', { class: 'icon-btn', 'aria-label': 'Close preview', html: I.x, onclick: () => d.close() })),
    h('div', { class: 'pv-body' },
      many ? h('button', { class: 'pv-nav prev', 'aria-label': 'Previous', html: I.left, onclick: () => step(-1) }) : null,
      body,
      many ? h('button', { class: 'pv-nav next', 'aria-label': 'Next', html: I.right, onclick: () => step(1) }) : null));
}
function step(n) { pv.i = (pv.i + n + pv.list.length) % pv.list.length; showPreview(); }
$('#preview').addEventListener('close', () => $('#preview').replaceChildren());
$('#preview').addEventListener('keydown', ev => {
  if (ev.key === 'ArrowLeft') step(-1);
  if (ev.key === 'ArrowRight') step(1);
});
let touchX = null;
$('#preview').addEventListener('touchstart', ev => { touchX = ev.touches[0].clientX; }, { passive: true });
$('#preview').addEventListener('touchend', ev => {
  if (touchX == null || pv.list.length < 2) return;
  const dx = ev.changedTouches[0].clientX - touchX; touchX = null;
  if (Math.abs(dx) > 60) step(dx < 0 ? 1 : -1);
});

/* ------------------------------------------------------------------ *
 * Drive & server panel
 * ------------------------------------------------------------------ */
const cp = { tab: 'commands', timer: null, busy: false, st: null, done: false };
function openControl() {
  closeMenu();
  const d = $('#control');
  cp.done = false;
  d.replaceChildren(
    h('div', { class: 'pv-head' },
      h('div', { class: 't' }, 'Drive & server', h('small', {}, 'Every action shows the exact commands it runs')),
      h('button', { class: 'icon-btn', 'aria-label': 'Close', html: I.x, onclick: () => d.close() })),
    h('div', { class: 'cp-body' },
      h('div', { class: 'cp-side', id: 'cp-cards' }, h('div', { class: 'muted' }, 'Checking the Pi…')),
      h('div', { class: 'cp-log' },
        h('div', { class: 'tabs', role: 'tablist' },
          h('button', { class: 'tab on', dataset: { tab: 'commands' }, role: 'tab', onclick: () => setTab('commands') }, 'Command log'),
          h('button', { class: 'tab', dataset: { tab: 'app' }, role: 'tab', onclick: () => setTab('app') }, 'App log'),
          h('span', { class: 'live' }, h('i'), 'Live')),
        h('pre', { class: 'logbox', id: 'cp-log', 'aria-live': 'polite' }, 'Loading…'))));
  if (!d.open) d.showModal();
  cp.tab = 'commands';
  pollControl();
  clearInterval(cp.timer);
  cp.timer = setInterval(pollControl, 3000);
}
$('#control').addEventListener('close', () => { clearInterval(cp.timer); cp.timer = null; if (state.signedIn && !cp.done) refresh(); });
function setTab(t) {
  cp.tab = t;
  for (const b of $$('#control .tab')) b.classList.toggle('on', b.dataset.tab === t);
  $('#cp-log').textContent = 'Loading…';
  loadLog(true);
}
function pollControl() { if (!cp.busy) loadStatus(); loadLog(); }
async function loadStatus() {
  try { cp.st = await api('GET', '/api/control/status'); renderCards(); }
  catch (e) { if (e.status !== 401) $('#cp-cards').replaceChildren(h('div', { class: 'card' }, h('h3', {}, ico('warn'), 'Drive controls unavailable'), h('p', { class: 'meta' }, e.message))); }
}
async function loadLog(force) {
  const box = $('#cp-log'); if (!box) return;
  const tab = cp.tab;
  try {
    const r = await api('GET', '/api/control/log?' + qs({ which: tab }));
    if (tab !== cp.tab) return;
    const atBottom = force || box.scrollHeight - box.scrollTop - box.clientHeight < 40;
    const text = r.text || '';
    if (box.dataset.raw === text && !force) return;
    box.dataset.raw = text;
    box.replaceChildren(...text.split('\n').map(logLine));
    if (atBottom) box.scrollTop = box.scrollHeight;
  } catch (e) { if (e.status !== 401) box.textContent = e.message; }
}
function logLine(line) {
  const m = line.match(/^(\d{4}-\d\d-\d\d[ T][\d:]+(?:[+-]\d{4}|Z)?)\s(.*)$/);
  const ts = m ? m[1] : '', body = m ? m[2] : line;
  const t = body.trimStart();
  const cls = t.startsWith('$ ') ? 'l-cmd' : t.startsWith('✓') ? 'l-ok' : t.startsWith('✗') || /\(exit code/.test(t) ? 'l-bad'
    : t.startsWith('!') ? 'l-warn' : /\] [▶✓✗]/.test(t) ? (t.includes('✗') ? 'l-bad' : t.includes('✓') ? 'l-ok' : 'l-head')
    : body.startsWith('    ') ? 'l-out' : '';
  return h('span', {}, ts ? h('span', { class: 'l-ts' }, ts.slice(5) + '  ') : null, h('span', { class: cls }, body), '\n');
}
function renderCards() {
  const st = cp.st, box = $('#cp-cards'); if (!st || !box) return;
  const busy = cp.busy;
  const btn = (icon, label, action, opts = {}) => h('button', {
    class: 'btn ' + (opts.cls || ''), disabled: busy || opts.disabled, onclick: () => controlAction(action),
  }, ico(icon), label);
  let pill, meta;
  if (!st.configured) { pill = h('span', { class: 'pill bad' }, 'Not set up'); meta = ['Run setup-pifiles.sh on the Pi first.']; }
  else if (st.mounted) {
    pill = h('span', { class: 'pill on' }, 'Mounted');
    const pct = st.total ? ((st.total - st.free) / st.total) * 100 : 0;
    const bar = h('div', { class: 'bar' }, h('span')); bar.firstChild.style.width = pct.toFixed(1) + '%';
    meta = [bar, `${fmtSize(st.free)} free of ${fmtSize(st.total)}`, h('br'), 'Your files are at ', h('code', {}, st.root)];
  } else if (st.present) { pill = h('span', { class: 'pill warn' }, 'Plugged in, not mounted'); meta = ['Mount it to use your files.']; }
  else { pill = h('span', { class: 'pill' }, 'Not plugged in'); meta = ['Plug the drive into a blue USB port. It mounts automatically after a few seconds.']; }
  const dev = [st.model, st.device].filter(Boolean).join(' · ');
  const drive = h('div', { class: 'card' },
    h('h3', {}, ico('drive'), 'USB drive', pill),
    h('p', { class: 'meta' }, ...meta, dev ? h('br') : null, dev ? h('span', {}, dev) : null),
    h('div', { class: 'btns' },
      btn('plug', 'Mount', 'mount', { disabled: !st.present || st.mounted }),
      btn('eject', 'Eject', 'eject', { disabled: !st.present && !st.mounted, cls: 'primary' })));
  const running = st.app === 'active';
  const app = h('div', { class: 'card' },
    h('h3', {}, ico('server'), 'PiFiles app', h('span', { class: 'pill ' + (running ? 'on' : 'bad') }, running ? 'Running' : st.app)),
    h('p', { class: 'meta' }, st.app_boot === 'enabled' ? 'Starts automatically when the Pi boots.' : 'Does not start at boot.', h('br'),
      'Address: ', h('code', {}, `${location.host}`)),
    h('div', { class: 'btns' }, btn('restart', 'Restart', 'restart'), btn('power', 'Stop', 'stop', { cls: 'danger' })));
  const cards = [drive, app];
  if (st.backup_configured) cards.push(h('div', { class: 'card' },
    h('h3', {}, ico('backup'), 'Backup'),
    h('p', { class: 'meta' }, st.backup_last ? 'Last: ' + st.backup_last : 'No backup has run yet. It runs nightly at 2:30 AM.'),
    h('div', { class: 'btns' }, btn('backup', 'Run backup now', 'backup', { disabled: !st.mounted }))));
  cards.push(h('div', { class: 'card off' },
    h('h3', {}, ico('power'), 'Done for now?'),
    h('p', { class: 'meta' }, 'Stops the app and ejects the drive so you can unplug it. To turn it back on later, run ', h('code', {}, 'pifiles-ctl start'), ' on the Pi.'),
    h('div', { class: 'btns' }, btn('power', 'Stop app & eject', 'off', { cls: 'danger' }))));
  box.replaceChildren(...cards);
}
const uploadsBusy = () => up.items.some(i => i.status === 'queued' || i.status === 'sending');
async function controlAction(action) {
  const warnUp = uploadsBusy() ? ' Uploads still in progress will fail.' : '';
  const asks = {
    eject: ['Eject the USB drive?', 'Your files stay on the drive. PiFiles will show "drive not connected" until you plug it back in.' + warnUp, 'Eject'],
    stop: ['Stop the PiFiles app?', 'This page will go offline. To start it again, run pifiles-ctl start on the Pi.' + warnUp, 'Stop app'],
    off: ['Stop the app and eject the drive?', 'Safe to unplug afterwards. To turn it back on, plug the drive in and run pifiles-ctl start on the Pi.' + warnUp, 'Stop & eject'],
    restart: ['Restart the PiFiles app?', 'The page reconnects by itself in a few seconds.' + warnUp, 'Restart'],
  };
  if (asks[action]) {
    const [title, text, ok] = asks[action];
    if (!await confirmBox({ title, text, ok, danger: action !== 'restart' })) return;
  }
  cp.busy = true; renderCards();
  try {
    const r = await api('POST', '/api/control/run', { action });
    const last = (r.output || '').split('\n').filter(l => /^[✓✗]/.test(l)).pop() || (r.ok ? 'Done' : 'Failed');
    toast(last.replace(/^[✓✗]\s*/, ''), r.ok ? 'ok' : 'error');
    if (r.ok && (action === 'stop' || action === 'off')) return showStopped(action);
    if (r.ok && action === 'restart') return reconnect();
  } catch (e) {
    toast(e.message, 'error');
  } finally {
    cp.busy = false;
    if (!cp.done) { loadStatus(); loadLog(true); }
  }
}
function showStopped(action) {
  cp.done = true; clearInterval(cp.timer);
  const d = $('#control');
  d.replaceChildren(h('div', { class: 'cp-done' }, h('div', {},
    ico('power'),
    h('h2', {}, action === 'off' ? 'Stopped, and the drive is ejected' : 'PiFiles is stopping'),
    h('p', { class: 'meta' }, action === 'off' ? 'You can unplug the USB drive now. ' : '', 'To turn PiFiles back on, run this on the Pi:'),
    h('code', {}, 'pifiles-ctl start'),
    h('p', { class: 'meta' }, 'Then reload this page.'))));
  state.signedIn = false;
}
async function reconnect() {
  cp.done = true; clearInterval(cp.timer);
  const d = $('#control');
  d.replaceChildren(h('div', { class: 'cp-done' }, h('div', {}, ico('restart'), h('h2', {}, 'Restarting PiFiles…'), h('p', { class: 'meta' }, 'Reconnecting automatically.'))));
  await new Promise(r => setTimeout(r, 3500));
  for (let i = 0; i < 40; i++) {
    try { const r = await fetch('/api/session', { cache: 'no-store' }); if (r.ok) { location.reload(); return; } } catch {}
    await new Promise(r => setTimeout(r, 1500));
  }
  d.replaceChildren(h('div', { class: 'cp-done' }, h('div', {}, ico('warn'), h('h2', {}, "PiFiles didn't come back"), h('p', { class: 'meta' }, 'On the Pi, run:'), h('code', {}, 'pifiles-ctl applog'))));
}

/* ------------------------------------------------------------------ *
 * Activity (file changes and sign-ins, from the database)
 * ------------------------------------------------------------------ */
const act = { kind: '', next: null, busy: false, gen: 0 };
const ACT_LABEL = {
  upload: ['Uploaded', 'on'], mkdir: ['New folder', 'on'], rename: ['Renamed', ''], move: ['Moved', ''],
  delete: ['Deleted', 'bad'], download: ['Downloaded', ''], zip: ['Downloaded zip', ''],
};
const LOGIN_LABEL = { ok: ['Signed in', 'on'], wrong_password: ['Wrong password', 'warn'], locked: ['Locked out', 'bad'], no_password_set: ['No password set', 'bad'] };
function openActivity() {
  closeMenu();
  const d = $('#activity');
  const tab = (k, label) => h('button', { class: 'tab' + (act.kind === k ? ' on' : ''), dataset: { kind: k }, role: 'tab', onclick: () => { act.kind = k; openActivity(); } }, label);
  d.replaceChildren(
    h('div', { class: 'pv-head' },
      h('div', { class: 't' }, 'Activity', h('small', {}, 'File changes and sign-ins, newest first')),
      h('button', { class: 'icon-btn', 'aria-label': 'Close', html: I.x, onclick: () => d.close() })),
    h('div', { class: 'tabs', role: 'tablist' }, tab('', 'All'), tab('file', 'Files'), tab('login', 'Sign-ins')),
    h('div', { class: 'act-body', id: 'act-body' },
      h('table', { class: 'act-table' },
        h('thead', {}, h('tr', {}, h('th', {}, 'Time'), h('th', {}, 'Action'), h('th', {}, 'Path'), h('th', {}, 'Device'), h('th', {}, 'Tailscale account'))),
        h('tbody', { id: 'act-rows' })),
      h('div', { class: 'act-more', id: 'act-more' }, h('span', { class: 'muted' }, 'Loading…'))));
  if (!d.open) d.showModal();
  act.next = null; act.busy = false; act.gen++;
  loadActivity();
}
function actRow(e) {
  let label, cls, path;
  if (e.kind === 'login') {
    [label, cls] = LOGIN_LABEL[e.reason] || [e.success ? 'Signed in' : 'Sign-in failed', e.success ? 'on' : 'bad'];
    path = null;
  } else {
    [label, cls] = ACT_LABEL[e.action] || [e.action, ''];
    path = [ '/' + e.path, e.new_path != null ? h('span', { class: 'to' }, ' → /' + e.new_path) : null,
      e.bytes != null ? h('span', { class: 'to' }, '  ' + fmtSize(e.bytes)) : null ];
  }
  return h('tr', {},
    h('td', { class: 'when', title: dfFull.format(new Date(e.ts * 1000)) }, fmtDate(e.ts) + (new Date(e.ts * 1000).toDateString() === new Date().toDateString() ? '' : ' ' + dfToday.format(new Date(e.ts * 1000)))),
    h('td', { class: 'what' }, h('span', { class: 'pill ' + cls }, label)),
    h('td', { class: 'path' + (path ? '' : ' blank') }, path || h('span', { class: 'to' }, '—')),
    h('td', { class: 'who ip' }, e.ip),
    h('td', { class: 'who acct' + (e.ts_login ? '' : ' blank') }, e.ts_login || '—'));
}
async function loadActivity() {
  if (act.busy) return;
  act.busy = true;
  const gen = act.gen, more = $('#act-more');
  try {
    const q = { limit: 100 };
    if (act.kind) q.kind = act.kind;
    if (act.next) q.before = act.next;
    const r = await api('GET', '/api/activity?' + qs(q));
    const rows = $('#act-rows'); if (!rows || gen !== act.gen) return;
    rows.append(...r.items.map(actRow));
    act.next = r.next;
    if (!rows.children.length) more.replaceChildren(h('div', { class: 'act-empty' }, 'Nothing yet. Uploads, changes and sign-ins will show up here.'));
    else if (r.next) more.replaceChildren(h('button', { class: 'btn', onclick: loadActivity }, 'Load more'));
    else more.replaceChildren(h('span', { class: 'muted' }, `That's everything from the last ${r.retention_days} days.`));
  } catch (e) {
    if (e.status !== 401 && more && gen === act.gen) more.replaceChildren(h('span', { class: 'muted' }, e.message));
  } finally { if (gen === act.gen) act.busy = false; }
}

/* ------------------------------------------------------------------ *
 * Uploads
 * ------------------------------------------------------------------ */
const up = { items: [], active: 0, max: 2, collapsed: false };
async function startUpload(list) {
  list = list.filter(x => x.file);
  if (!list.length) return;
  if (!state.ready) return toast('The storage drive is not connected.', 'error');
  const total = list.reduce((a, x) => a + x.file.size, 0);
  if (state.disk && total > state.disk.free) return toast(`Not enough space: these need ${fmtSize(total)} but only ${fmtSize(state.disk.free)} is free.`, 'error');
  const target = state.path;
  let mode = 'rename';
  if (!state.search) {
    const existing = new Set(state.entries.map(e => e.name));
    const clashes = [...new Set(list.map(x => x.rel.split('/')[0]))].filter(n => existing.has(n));
    if (clashes.length) {
      const r = await confirmBox({
        title: clashes.length === 1 ? `“${clashes[0]}” already exists` : `${clashes.length} items already exist here`,
        text: 'Replace them, or keep both? Keeping both adds a number to the new copy’s name. Folders are merged either way.',
        choices: [{ label: 'Keep both', value: 'rename' }, { label: 'Replace', value: 'overwrite', cls: 'primary' }],
      });
      if (!r) return;
      mode = r;
    }
  }
  for (const x of list) {
    const it = { file: x.file, rel: x.rel, dir: target, mode, status: 'queued', loaded: 0, error: '' };
    it.el = h('li', { class: 'up-item queued' }, h('span', { class: 'nm', title: x.rel }, x.rel), h('span', { class: 'st' }, 'Waiting'),
      h('div', { class: 'mini' }, h('span')), h('span', { class: 'err' }));
    $('#up-list').append(it.el);
    up.items.push(it);
  }
  $('#uploads').classList.remove('hidden');
  pump();
}
function pump() {
  while (up.active < up.max) {
    const it = up.items.find(i => i.status === 'queued');
    if (!it) break;
    send(it);
  }
  paintUploads();
}
function send(it) {
  it.status = 'sending'; it.loaded = 0; it.error = ''; up.active++;
  const x = new XMLHttpRequest(); it.xhr = x;
  x.open('PUT', '/api/upload?' + qs({ path: it.dir, name: it.rel, mode: it.mode }));
  x.withCredentials = true;
  x.setRequestHeader('X-PiFiles', '1');
  x.setRequestHeader('Content-Type', 'application/octet-stream');
  if (it.file.lastModified) x.setRequestHeader('X-Last-Modified', String(it.file.lastModified));
  x.upload.onprogress = ev => { it.loaded = ev.loaded; paintSoon(); };
  x.onload = () => {
    if (x.status === 201) { it.status = 'done'; it.loaded = it.file.size; }
    else {
      it.status = 'failed';
      try { it.error = JSON.parse(x.responseText).error; } catch { it.error = 'Error ' + x.status; }
      if (x.status === 401) showLogin('Your session ended. Please sign in again.');
    }
    finish(it);
  };
  x.onerror = () => { it.status = 'failed'; it.error = 'Connection to the Pi was lost'; finish(it); };
  x.onabort = () => { it.status = 'cancelled'; finish(it); };
  x.send(it.file);
}
let refreshTimer = null;
function finish(it) {
  up.active--; it.xhr = null;
  if (it.dir === state.path && !state.search) { clearTimeout(refreshTimer); refreshTimer = setTimeout(refresh, 400); }
  pump();
  if (!up.items.some(i => i.status === 'queued' || i.status === 'sending')) {
    const done = up.items.filter(i => i.status === 'done').length, failed = up.items.filter(i => i.status === 'failed').length;
    if (done || failed) toast(failed ? `${done} uploaded, ${failed} failed` : `Uploaded ${done} file${done === 1 ? '' : 's'}`, failed ? 'error' : 'ok');
    refresh();
  }
}
let paintQueued = false;
function paintSoon() { if (!paintQueued) { paintQueued = true; requestAnimationFrame(() => { paintQueued = false; paintUploads(); }); } }
function paintUploads() {
  const items = up.items.filter(i => i.status !== 'cancelled');
  const total = items.reduce((a, i) => a + i.file.size, 0) || 1;
  const loaded = items.reduce((a, i) => a + Math.min(i.loaded, i.file.size), 0);
  const done = items.filter(i => i.status === 'done').length, failed = items.filter(i => i.status === 'failed').length;
  const busy = up.items.some(i => i.status === 'queued' || i.status === 'sending');
  const pct = Math.round((loaded / total) * 100);
  $('#up-title').replaceChildren(
    busy ? `Uploading ${done + 1 > items.length ? items.length : done + 1} of ${items.length}` : failed ? `${failed} upload${failed > 1 ? 's' : ''} failed` : `${done} upload${done === 1 ? '' : 's'} complete`,
    h('small', {}, busy ? `${pct}% · ${fmtSize(loaded)} of ${fmtSize(total)}` : `to /${up.items.length ? up.items[up.items.length - 1].dir : ''}`));
  $('#up-bar').style.width = (busy ? pct : 100) + '%';
  $('#up-cancel').classList.toggle('hidden', !busy);
  $('#up-retry').classList.toggle('hidden', busy || !failed);
  for (const it of up.items) {
    it.el.className = 'up-item ' + it.status;
    const st = $('.st', it.el);
    st.textContent = it.status === 'sending' ? Math.round((it.loaded / (it.file.size || 1)) * 100) + '%'
      : { queued: 'Waiting', done: 'Done', failed: 'Failed', cancelled: 'Cancelled' }[it.status];
    $('.mini span', it.el).style.width = ((it.loaded / (it.file.size || 1)) * 100) + '%';
    $('.err', it.el).textContent = it.error || '';
  }
}
$('#up-title').addEventListener('click', () => {
  up.collapsed = !up.collapsed;
  $('#uploads').classList.toggle('collapsed', up.collapsed);
  $('#up-title').setAttribute('aria-expanded', String(!up.collapsed));
});
$('#up-cancel').addEventListener('click', () => {
  for (const it of up.items) {
    if (it.status === 'queued') { it.status = 'cancelled'; }
    else if (it.status === 'sending' && it.xhr) it.xhr.abort();
  }
  paintUploads();
});
$('#up-retry').addEventListener('click', () => {
  for (const it of up.items) if (it.status === 'failed') { it.status = 'queued'; it.mode = it.mode || 'rename'; }
  pump();
});
$('#up-close').innerHTML = I.x;
$('#up-close').addEventListener('click', () => {
  if (up.items.some(i => i.status === 'queued' || i.status === 'sending')) {
    up.collapsed = true; $('#uploads').classList.add('collapsed'); return;
  }
  up.items = []; $('#up-list').replaceChildren(); $('#uploads').classList.add('hidden');
});
window.addEventListener('beforeunload', ev => {
  if (up.items.some(i => i.status === 'queued' || i.status === 'sending')) { ev.preventDefault(); ev.returnValue = ''; }
});

/* pickers */
$('#btn-upload').append(ico('upload'), 'Upload');
$('#btn-upload-dir').append(ico('uploadDir'), h('span', {}, 'Upload folder'));
$('#btn-mkdir').append(ico('plusDir'), h('span', { class: 'hide-sm' }, 'New folder'));
$('#btn-mkdir').setAttribute('aria-label', 'New folder');
if (matchMedia('(pointer:coarse)').matches || !('webkitdirectory' in $('#dir-input'))) $('#btn-upload-dir').classList.add('hidden');
$('#btn-upload').addEventListener('click', () => $('#file-input').click());
$('#btn-upload-dir').addEventListener('click', () => $('#dir-input').click());
$('#btn-mkdir').addEventListener('click', newFolder);
$('#file-input').addEventListener('change', ev => {
  startUpload([...ev.target.files].map(f => ({ file: f, rel: f.name }))); ev.target.value = '';
});
$('#dir-input').addEventListener('change', ev => {
  startUpload([...ev.target.files].map(f => ({ file: f, rel: f.webkitRelativePath || f.name }))); ev.target.value = '';
});

/* drag and drop */
let dragDepth = 0;
const hasFiles = ev => ev.dataTransfer && [...ev.dataTransfer.types].includes('Files');
window.addEventListener('dragenter', ev => {
  if (!hasFiles(ev) || !state.signedIn || !state.ready) return;
  ev.preventDefault(); dragDepth++;
  $('#drop-box').replaceChildren(ico('upload'), 'Drop to upload to ', h('b', {}, '/' + state.path));
  $('#drop').classList.remove('hidden');
});
window.addEventListener('dragover', ev => { if (hasFiles(ev)) ev.preventDefault(); });
window.addEventListener('dragleave', ev => { if (hasFiles(ev) && --dragDepth <= 0) { dragDepth = 0; $('#drop').classList.add('hidden'); } });
window.addEventListener('drop', async ev => {
  if (!hasFiles(ev)) return;
  ev.preventDefault(); dragDepth = 0; $('#drop').classList.add('hidden');
  if (!state.signedIn || !state.ready) return;
  const entries = [...ev.dataTransfer.items].filter(i => i.kind === 'file').map(i => i.webkitGetAsEntry && i.webkitGetAsEntry()).filter(Boolean);
  const plain = [...ev.dataTransfer.files];
  if (!entries.length) return startUpload(plain.map(f => ({ file: f, rel: f.name })));
  const out = [];
  async function walk(entry, prefix) {
    if (entry.isFile) {
      const f = await new Promise((res, rej) => entry.file(res, rej));
      out.push({ file: f, rel: prefix + f.name });
    } else if (entry.isDirectory) {
      const reader = entry.createReader(); let batch;
      do {
        batch = await new Promise((res, rej) => reader.readEntries(res, rej));
        for (const c of batch) await walk(c, prefix + entry.name + '/');
      } while (batch.length);
    }
  }
  try { for (const en of entries) await walk(en, ''); }
  catch { toast("Couldn't read some of the dropped files", 'error'); }
  startUpload(out);
});

/* ------------------------------------------------------------------ *
 * Search, selection bar, keyboard, misc
 * ------------------------------------------------------------------ */
$('#search-icon').replaceWith(ico('search'));
let searchTimer = null;
function clearSearch() { state.search = ''; $('#search').value = ''; }
$('#search').addEventListener('input', ev => {
  if (/^(iddqd|idkfa)$/i.test(ev.target.value.trim())) { location.href = '/doom'; return; }
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => { state.search = ev.target.value.trim(); state.sel.clear(); refresh(); }, 300);
});
$('#search').addEventListener('keydown', ev => { if (ev.key === 'Escape') { clearSearch(); refresh(); ev.target.blur(); } });

const ACT = {
  download: () => download(selected()),
  move: () => moveEntries(selected()),
  rename: () => { const s = selected(); if (s.length === 1) renameEntry(s[0]); },
  delete: () => deleteEntries(selected()),
  clear: () => { state.sel.clear(); render(); },
};
for (const b of $$('#selbar [data-act]')) {
  const icons = { download: 'download', move: 'move', rename: 'rename', delete: 'trash', clear: 'x' };
  const labels = { download: 'Download', move: 'Move', rename: 'Rename', delete: 'Delete' };
  b.append(ico(icons[b.dataset.act]));
  if (labels[b.dataset.act]) b.append(h('span', { class: 'hide-sm' }, labels[b.dataset.act]));
  b.setAttribute('aria-label', labels[b.dataset.act] || 'Clear selection');
  b.addEventListener('click', ACT[b.dataset.act]);
}
document.addEventListener('keydown', ev => {
  if (!state.signedIn || $('#dlg').open || $('#preview').open || $('#control').open || $('#activity').open) return;
  const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement.tagName) && document.activeElement.type !== 'checkbox';
  if (typing) return;
  if (ev.key === 'Escape') { closeMenu(); if (state.sel.size) { state.sel.clear(); render(); } }
  else if ((ev.key === 'Delete' || ev.key === 'Backspace') && state.sel.size) { ev.preventDefault(); ACT.delete(); }
  else if (ev.key === 'F2' && state.sel.size === 1) { ev.preventDefault(); ACT.rename(); }
  else if ((ev.ctrlKey || ev.metaKey) && ev.key.toLowerCase() === 'a') { ev.preventDefault(); state.sel = new Set(state.entries.map(e => e.p)); render(); }
  else if (ev.key === '/') { ev.preventDefault(); $('#search').focus(); }
});
/* shh: the Konami code opens DOOM */
const KONAMI = ['ArrowUp', 'ArrowUp', 'ArrowDown', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'ArrowLeft', 'ArrowRight', 'b', 'a'];
let konami = 0;
document.addEventListener('keydown', ev => {
  if (!state.signedIn) return;
  const k = ev.key.length === 1 ? ev.key.toLowerCase() : ev.key;
  konami = k === KONAMI[konami] ? konami + 1 : (k === KONAMI[0] ? 1 : 0);
  if (konami === KONAMI.length) { konami = 0; location.href = '/doom'; }
});
document.addEventListener('visibilitychange', () => { if (!document.hidden && state.signedIn && !$('#dlg').open) refresh(); });

let toastBox = $('#toasts');
function toast(msg, type = 'ok', ms = 3500) {
  if (!msg) return;
  const t = h('div', { class: 'toast ' + type, role: 'status' }, msg);
  toastBox.append(t);
  setTimeout(() => { t.classList.add('out'); setTimeout(() => t.remove(), 300); }, type === 'error' ? 6000 : ms);
}

$('#brand-mark').innerHTML = I.folder;
$('#meter').setAttribute('role', 'button');
$('#meter').setAttribute('tabindex', '0');
$('#meter').addEventListener('click', () => openControl());
$('#meter').addEventListener('keydown', ev => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); openControl(); } });
boot();
</script>
</body>
</html>
PIFILES_HTML_EOF

sudo tee "$APP_DIR/doom.html" >/dev/null <<'PIFILES_DOOM_EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover, user-scalable=no">
<meta name="theme-color" content="#0b0b0c">
<meta name="referrer" content="no-referrer">
<title>PiFiles · DOOM</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%23b3201f'/%3E%3Cpath d='M9 22V10h5a6 6 0 0 1 0 12zM13 14v4h1a2 2 0 0 0 0-4z' fill='white'/%3E%3C/svg%3E">
<style>
*{box-sizing:border-box}
html,body{margin:0;height:100%;background:#0b0b0c;color:#d8d4cc;font:14px/1.4 ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;overflow:hidden;-webkit-tap-highlight-color:transparent;-webkit-user-select:none;user-select:none;touch-action:manipulation}
.bar{position:fixed;top:0;left:0;right:0;display:flex;align-items:center;gap:12px;padding:10px 14px;z-index:5;background:linear-gradient(#0b0b0cee,#0b0b0c00)}
.bar a{color:#d8d4cc;text-decoration:none;display:inline-flex;align-items:center;gap:6px;padding:6px 10px;border-radius:8px;border:1px solid #2b2a28;background:#141414}
.bar a:hover{background:#1e1d1c}
.bar .t{font-weight:700;letter-spacing:.14em;color:#e2402b;font-size:13px}
.bar .help{margin-left:auto;color:#8b877f;font-size:12.5px}
.bar kbd{font:11.5px ui-monospace,Menlo,monospace;background:#1c1b1a;border:1px solid #33312e;border-bottom-width:2px;border-radius:5px;padding:1px 5px;color:#cfcac0}
.stage{position:fixed;inset:0;display:grid;place-items:center;padding:52px 10px 10px}
canvas{width:min(100%,calc((100vh - 70px) * 4 / 3));height:auto;aspect-ratio:4/3;image-rendering:pixelated;image-rendering:crisp-edges;background:#000;border-radius:6px;box-shadow:0 0 0 1px #222,0 20px 60px #000}
.start{position:fixed;inset:0;display:grid;place-items:center;z-index:6;background:#0b0b0cd9;cursor:pointer;text-align:center}
.start b{display:block;font-size:42px;letter-spacing:.3em;color:#e2402b;margin-bottom:8px;text-shadow:0 2px 0 #5a0d0b}
.start span{color:#a7a39a}
.start small{display:block;margin-top:14px;color:#6f6b64;max-width:420px;padding:0 20px}
.msg{color:#e2402b}
.hidden{display:none!important}
.pad{position:fixed;left:0;right:0;bottom:0;display:none;justify-content:space-between;align-items:flex-end;padding:0 14px calc(14px + env(safe-area-inset-bottom));z-index:4;pointer-events:none}
.pad .grp{display:grid;gap:8px;pointer-events:auto}
.dpad{grid-template-columns:repeat(3,56px);grid-template-rows:repeat(3,56px)}
.acts{grid-template-columns:repeat(2,64px)}
.pad button{border:1px solid #3a3835;background:#1a1918cc;color:#e6e1d8;border-radius:14px;font:600 13px ui-sans-serif,system-ui,sans-serif;touch-action:none}
.pad button.on{background:#e2402b;border-color:#e2402b;color:#fff}
.pad .fire{grid-column:span 2;height:64px;background:#5a1410cc;border-color:#8e221b}
.pad .sm{height:44px;font-size:12px}
.up{grid-column:2}.lf{grid-column:1;grid-row:2}.rt{grid-column:3;grid-row:2}.dn{grid-column:2;grid-row:3}
@media (pointer:coarse){.pad{display:flex}.bar .help{display:none}canvas{width:min(100%,calc((100vh - 250px) * 4 / 3))}.stage{place-items:start center;padding-top:60px}}
</style>
</head>
<body>
<div class="bar">
  <a href="/" id="back">&larr; PiFiles</a>
  <span class="t">DOOM</span>
  <span class="help"><kbd>&uarr;</kbd><kbd>&darr;</kbd><kbd>&larr;</kbd><kbd>&rarr;</kbd> move &nbsp; <kbd>Ctrl</kbd> fire &nbsp; <kbd>Space</kbd> open &nbsp; <kbd>Shift</kbd> run &nbsp; <kbd>,</kbd><kbd>.</kbd> strafe &nbsp; <kbd>1</kbd>-<kbd>7</kbd> weapons &nbsp; <kbd>Esc</kbd> menu</span>
</div>
<div class="stage"><canvas id="screen" width="640" height="400"></canvas></div>
<div class="start" id="start">
  <div>
    <b>DOOM</b>
    <span id="start-text">Click or tap to play</span>
    <small>Shareware episode 1, Knee-Deep in the Dead. The original DOOM engine compiled to WebAssembly, running in your browser. No sound in this port.</small>
  </div>
</div>
<div class="pad" id="pad">
  <div class="grp dpad">
    <button class="up" data-k="173" aria-label="Forward">&#9650;</button>
    <button class="lf" data-k="172" aria-label="Turn left">&#9664;</button>
    <button class="rt" data-k="174" aria-label="Turn right">&#9654;</button>
    <button class="dn" data-k="175" aria-label="Back">&#9660;</button>
  </div>
  <div class="grp acts">
    <button class="sm" data-k="27">Menu</button>
    <button class="sm" data-k="13">Enter</button>
    <button class="sm" data-k="32">Use</button>
    <button class="sm" data-k="121">Y</button>
    <button class="fire" data-k="157">FIRE</button>
  </div>
</div>
<script>
'use strict';
const canvas = document.getElementById('screen');
const ctx = canvas.getContext('2d');
const W = 640, H = 400;
const memory = new WebAssembly.Memory({ initial: 108 });
let game = null, started = false;

// Browser key -> DOOM key code
function doomKey(ev) {
  const map = { 8: 127, 9: 9, 13: 13, 16: 182, 17: 157, 18: 184, 27: 27, 32: 32,
    37: 172, 38: 173, 39: 174, 40: 175, 188: 44, 190: 46, 189: 45, 187: 61 };
  const c = ev.keyCode;
  if (c in map) return map[c];
  if (c >= 65 && c <= 90) return c + 32;
  if (c >= 48 && c <= 57) return c;
  if (c >= 112 && c <= 123) return c + 75;
  return 0;
}
function send(down, key) { if (game && key) game.exports.add_browser_event(down ? 0 : 1, key); }

function draw(ptr) {
  const px = new Uint8ClampedArray(memory.buffer, ptr, W * H * 4);
  ctx.putImageData(new ImageData(px, W, H), 0, 0);
}
const quiet = () => {};

async function start() {
  if (started) return;
  started = true;
  const label = document.getElementById('start-text');
  label.textContent = 'Loading DOOM…';
  try {
    const imports = {
      js: {
        js_console_log: quiet, js_stdout: quiet,
        js_stderr: quiet,
        js_draw_screen: draw,
        js_milliseconds_since_start: () => performance.now(),
      },
      env: { memory },
    };
    const res = await fetch('/doom/doom.wasm', { credentials: 'same-origin' });
    if (res.status === 401) { location.href = '/'; return; }
    if (!res.ok) throw new Error(res.status === 404
      ? "DOOM isn't installed on this Pi. Re-run setup-pifiles.sh with --keep-data to download it."
      : 'Error ' + res.status);
    const { instance } = await WebAssembly.instantiateStreaming(res, imports);
    game = instance;
    game.exports.main();
    const loop = () => { game.exports.doom_loop_step(); requestAnimationFrame(loop); };
    requestAnimationFrame(loop);
    document.getElementById('start').classList.add('hidden');
  } catch (e) {
    started = false;
    label.textContent = e.message || String(e);
    label.className = 'msg';
  }
}
document.getElementById('start').addEventListener('click', start);

const PASS = new Set(['F5', 'F11', 'F12']);
window.addEventListener('keydown', ev => {
  if (!game) { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); start(); } return; }
  if (PASS.has(ev.key) || ((ev.ctrlKey || ev.metaKey) && (ev.key === 'r' || ev.key === 'w'))) return;
  ev.preventDefault();
  if (!ev.repeat) send(true, doomKey(ev));
});
window.addEventListener('keyup', ev => { if (game) { ev.preventDefault(); send(false, doomKey(ev)); } });
window.addEventListener('blur', () => { for (const k of [172, 173, 174, 175, 157, 182, 32]) send(false, k); });

// Touch controls
for (const b of document.querySelectorAll('#pad button')) {
  const k = Number(b.dataset.k);
  const down = ev => { ev.preventDefault(); if (!game) { start(); return; } b.classList.add('on'); b.setPointerCapture(ev.pointerId); send(true, k); };
  const up = ev => { ev.preventDefault(); if (!b.classList.contains('on')) return; b.classList.remove('on'); send(false, k); };
  b.addEventListener('pointerdown', down);
  b.addEventListener('pointerup', up);
  b.addEventListener('pointercancel', up);
  b.addEventListener('contextmenu', ev => ev.preventDefault());
}
</script>
</body>
</html>
PIFILES_DOOM_EOF

# --- Easter egg: DOOM (shareware episode, open-source WebAssembly port).
#     Downloaded from the npm registry and refused unless its checksum matches.
DOOM_VER="1.2.0"
DOOM_SHA512="8Bg2vGMSVBWMOAWsBmLl4+4CYClvYl7aKvWqjKK3CpMM+42gRQkql93Tm9kG23bQaT1YnxBGq/IufrV2vnQa/w=="
if [[ ! -f "$APP_DIR/doom/doom.wasm" ]]; then
  doom_tmp="$(mktemp -d)"
  if curl -fsSL -o "$doom_tmp/doom.tgz" "https://registry.npmjs.org/wasm-doom/-/wasm-doom-$DOOM_VER.tgz" \
     && [[ "$(python3 -c 'import base64,hashlib,sys; print(base64.b64encode(hashlib.sha512(open(sys.argv[1],"rb").read()).digest()).decode())' "$doom_tmp/doom.tgz")" == "$DOOM_SHA512" ]] \
     && tar -xzf "$doom_tmp/doom.tgz" -C "$doom_tmp" package/wasm/doom.wasm; then
    sudo install -d -m 755 "$APP_DIR/doom"
    sudo install -m 644 "$doom_tmp/package/wasm/doom.wasm" "$APP_DIR/doom/doom.wasm"
    ok "Installed a little something. Try typing iddqd in the PiFiles search box."
  else
    warn "Skipped the optional easter egg (download or checksum failed). Everything else works."
  fi
  rm -rf "$doom_tmp"
fi

sudo tee /usr/local/bin/pifiles-ctl >/dev/null <<'PIFILES_CTL_EOF'
#!/usr/bin/env python3
"""
pifiles-ctl - one place to control PiFiles and its USB drive.

  pifiles-ctl                      open the menu
  pifiles-ctl status [--json]      show drive and app status
  pifiles-ctl mount                mount the USB drive
  pifiles-ctl eject                unmount + power off the drive (safe to unplug)
  pifiles-ctl start | stop | restart     control the web app
  pifiles-ctl off                  stop the app AND eject the drive
  pifiles-ctl boot-on | boot-off   start the app automatically at boot, or not
  pifiles-ctl backup               run the backup now (if set up)
  pifiles-ctl passwd               change the PiFiles password
  pifiles-ctl log [N]              show the command log (last N lines)
  pifiles-ctl applog [N]           show the app's own log
  pifiles-ctl db                   database summary: table sizes, last 10 file events (read-only)
  pifiles-ctl --dry-run ACTION     print the commands without running them

Every action prints each command before it runs and records it, with its
output, in /var/log/pifiles-ctl.log. The PiFiles web page uses this same tool
(through a private socket, with a fixed list of allowed actions), so actions
from the browser and from the terminal appear in the same log.
"""

import ipaddress
import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import time

CONF_FILE = os.environ.get("PIFILES_CONF", "/etc/pifiles/pifiles.conf")
LOG_FILE = os.environ.get("PIFILES_CTL_LOG", "/var/log/pifiles-ctl.log")
BACKUP_LOG = "/var/log/pifiles-backup.log"
BACKUP_BIN = "/usr/local/bin/pifiles-backup"
PASSWD_BIN = "/usr/local/bin/pifiles-passwd"
APP_UNIT = "pifiles.service"
LOG_MAX = 1_000_000

ROOT_ACTIONS = {"mount", "eject", "start", "stop", "restart", "off",
                "boot-on", "boot-off", "backup", "passwd", "log", "applog", "db"}
WEB_ACTIONS = {"status", "mount", "eject", "off", "stop", "restart", "backup", "log", "applog"}


def load_conf():
    conf = {"PIFILES_ROOT": "/srv/files", "PIFILES_PORT": "8000"}
    try:
        with open(CONF_FILE) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    conf[k.strip()] = v.strip().strip("\"'")
    except OSError:
        pass
    return conf


CONF = load_conf()
ROOT = os.path.normpath(CONF.get("PIFILES_ROOT") or "/srv/files")
PORT = CONF.get("PIFILES_PORT") or "8000"
PUBLIC_URL = CONF.get("PIFILES_PUBLIC_URL") or ""
APP_USER = CONF.get("PIFILES_USER") or ""
DB_PATH = CONF.get("PIFILES_DB") or "/var/lib/pifiles/pifiles.db"
DRY = False
WEB = False
SOURCE = "terminal"
COLOR = sys.stdout.isatty()


class Fail(Exception):
    pass


# --------------------------------------------------------------------------- #
# Output + command log
# --------------------------------------------------------------------------- #
def c(code, text):
    return "\033[%sm%s\033[0m" % (code, text) if COLOR else text


class CommandLog:
    def __init__(self):
        self.fh = None
        self.failed = False

    def write(self, text):
        if self.failed or os.geteuid() != 0 or DRY:
            return
        try:
            if self.fh is None:
                if os.path.exists(LOG_FILE) and os.path.getsize(LOG_FILE) > LOG_MAX:
                    os.replace(LOG_FILE, LOG_FILE + ".1")
                fd = os.open(LOG_FILE, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o640)
                self.fh = os.fdopen(fd, "a", buffering=1)
            ts = time.strftime("%Y-%m-%d %H:%M:%S")
            for line in (text.splitlines() or [""]):
                self.fh.write("%s  %s\n" % (ts, line))
        except OSError:
            self.failed = True


LOG = CommandLog()


def say(text, log=True):
    print(text, flush=True)
    if log:
        LOG.write(text)


def ok(text):
    print(c("32", "✓ " + text), flush=True)
    LOG.write("✓ " + text)


def warn(text):
    print(c("33", "! " + text), flush=True)
    LOG.write("! " + text)


def run(cmd, log=True, timeout=180):
    """Print the command, run it, print + log its output. Returns (code, output)."""
    shown = "$ " + (cmd if isinstance(cmd, str) else shlex.join(cmd))
    print(c("36", shown), flush=True)
    if log:
        LOG.write(shown)
    if DRY:
        return 0, ""
    try:
        r = subprocess.run(cmd, shell=isinstance(cmd, str), stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, text=True, timeout=timeout)
        code, out = r.returncode, r.stdout.rstrip()
    except FileNotFoundError:
        code, out = 127, "command not found: " + (cmd if isinstance(cmd, str) else cmd[0])
    except subprocess.TimeoutExpired:
        code, out = 124, "timed out after %ds" % timeout
    if out:
        indented = "\n".join("    " + x for x in out.splitlines())
        print(c("2", indented), flush=True)
        if log:
            LOG.write(indented)
    if code != 0:
        print(c("31", "    (exit code %d)" % code), flush=True)
        if log:
            LOG.write("    (exit code %d)" % code)
    return code, out


def quiet(cmd):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


# --------------------------------------------------------------------------- #
# Status
# --------------------------------------------------------------------------- #
def drive_uuid():
    try:
        with open("/etc/fstab") as f:
            for line in f:
                fld = line.split()
                if len(fld) >= 2 and not fld[0].startswith("#") \
                        and os.path.normpath(fld[1]) == ROOT and fld[0].startswith("UUID="):
                    return fld[0][5:]
    except OSError:
        pass
    return None


def partition():
    u = drive_uuid()
    if not u:
        return None
    p = "/dev/disk/by-uuid/" + u
    return os.path.realpath(p) if os.path.exists(p) else None


def parent_disk(part):
    if not part:
        return None
    sysp = os.path.realpath("/sys/class/block/" + os.path.basename(part))
    parent = os.path.basename(os.path.dirname(sysp))
    return parent if os.path.isdir("/sys/block/" + parent) else None


def mounted_source():
    try:
        with open("/proc/self/mountinfo") as f:
            for line in f:
                pre, _, post = line.partition(" - ")
                fields = pre.split()
                mp = fields[4].encode().decode("unicode_escape")
                if os.path.normpath(mp) == ROOT:
                    return post.split()[1]
    except (OSError, IndexError, UnicodeDecodeError):
        pass
    return None


def read_sys(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def app_state():
    return quiet(["systemctl", "is-active", APP_UNIT]) or "unknown", \
        quiet(["systemctl", "is-enabled", APP_UNIT]) or "unknown"


def ts_name():
    out = quiet(["tailscale", "status", "--json"])
    try:
        return json.loads(out)["Self"]["DNSName"].split(".")[0] or socket.gethostname()
    except (ValueError, KeyError, TypeError, AttributeError):
        return socket.gethostname()


def last_backup():
    try:
        with open(BACKUP_LOG, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - 4096))
            lines = f.read().decode(errors="replace").strip().splitlines()
        return lines[-1] if lines else ""
    except OSError:
        return ""


def status():
    part = partition()
    src = mounted_source()
    disk = parent_disk(part)
    st = {
        "root": ROOT,
        "configured": drive_uuid() is not None,
        "present": part is not None,
        "device": part,
        "mounted": src is not None,
        "mounted_from": src,
        "model": " ".join(x for x in (read_sys("/sys/block/%s/device/vendor" % disk),
                                      read_sys("/sys/block/%s/device/model" % disk)) if x) if disk else "",
        "disk": disk,
        "total": None, "free": None, "used": None,
    }
    if st["mounted"]:
        try:
            du = shutil.disk_usage(ROOT)
            st.update(total=du.total, free=du.free, used=du.total - du.free)
        except OSError:
            pass
    st["app"], st["app_boot"] = app_state()
    st["backup_configured"] = os.path.exists(BACKUP_BIN)
    st["backup_last"] = last_backup() if st["backup_configured"] else ""
    st["db_path"] = DB_PATH
    st["db_bytes"] = db_size()
    st["host"] = socket.gethostname()
    st["port"] = PORT
    st["url"] = PUBLIC_URL
    return st


def db_size():
    """Database size on the microSD, including its WAL side files. None if missing."""
    if not os.path.exists(DB_PATH):
        return None
    total = 0
    for suffix in ("", "-wal", "-shm"):
        try:
            total += os.path.getsize(DB_PATH + suffix)
        except OSError:
            pass
    return total


def human(n):
    if n is None:
        return "?"
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return ("%.1f %s" % (n, unit)).replace(".0 ", " ")
        n /= 1024.0


def print_status(st, url=True):
    dot_on, dot_off, dot_mid = c("32", "●"), c("2", "○"), c("33", "●")
    if not st["configured"]:
        drive = dot_off + " Not set up yet (run setup-pifiles.sh)"
    elif st["mounted"]:
        drive = "%s Mounted at %s · %s free of %s" % (dot_on, st["root"], human(st["free"]), human(st["total"]))
        if st["model"] or st["device"]:
            drive += c("2", "  (%s)" % ", ".join(x for x in (st["model"], st["device"]) if x))
    elif st["present"]:
        drive = dot_mid + " Plugged in, not mounted"
    else:
        drive = dot_off + " Not plugged in"
    app = {"active": dot_on + " Running", "inactive": dot_off + " Stopped", "failed": c("31", "●") + " Crashed (see app log)"}\
        .get(st["app"], dot_mid + " " + st["app"].capitalize())
    app += c("2", " · starts at boot" if st["app_boot"] == "enabled" else " · does NOT start at boot")
    print("  Drive  : " + drive)
    print("  App    : " + app)
    if url:
        print("  Open   : " + (PUBLIC_URL or "http://%s:%s" % (ts_name(), st["port"])))
    if st["backup_configured"]:
        print("  Backup : " + (st["backup_last"] or "no backup has run yet"))
    if st.get("db_bytes") is not None:
        print("  DB     : %s  %s" % (human(st["db_bytes"]), c("2", st["db_path"])))


# --------------------------------------------------------------------------- #
# Actions
# --------------------------------------------------------------------------- #
def app_active():
    return quiet(["systemctl", "is-active", APP_UNIT]) == "active"


def a_mount():
    st = status()
    if not st["configured"]:
        raise Fail("The drive isn't set up yet. Run setup-pifiles.sh first.")
    if st["mounted"]:
        ok("Already mounted at %s." % ROOT)
        return
    if not st["present"]:
        raise Fail("Drive not detected. Plug it into a blue USB port and wait 5 seconds. "
                   "If you ejected it, unplug it and plug it back in.")
    code, out = run(["mount", ROOT])
    if code != 0 or not mounted_source() and not DRY:
        raise Fail("Couldn't mount the drive." + (" " + out.splitlines()[-1] if out else ""))
    ok("Mounted at %s. Your files are available." % ROOT)


def a_eject(stop_app_if_busy=False):
    st = status()
    if st["mounted"]:
        run(["sync"])
        code, out = run(["umount", ROOT])
        if code != 0 and "busy" in out.lower() and stop_app_if_busy and app_active():
            say("The app is still using the drive, so stopping it first.")
            run(["systemctl", "stop", APP_UNIT])
            code, out = run(["umount", ROOT])
        if code != 0:
            if "busy" in out.lower():
                if shutil.which("fuser"):
                    run(["fuser", "-vm", ROOT])
                raise Fail("Something is still using the drive, maybe an upload or download, "
                           "or a terminal open inside %s. Wait for it to finish (or run 'cd ~') and "
                           "try again, or use 'Stop app & eject'." % ROOT)
            raise Fail("Couldn't unmount the drive.")
        ok("Unmounted. Your files stay on the drive.")
    elif st["present"]:
        say("The drive isn't mounted.")
    else:
        say("No drive is plugged in. Nothing to eject.")
        return
    disk = parent_disk(partition())
    if disk:
        dev = "/dev/" + disk
        if shutil.which("udisksctl"):
            code, _ = run(["udisksctl", "power-off", "-b", dev])
        else:
            code, _ = run("sync && echo 1 > /sys/block/%s/device/delete" % shlex.quote(disk))
        if code == 0:
            ok("Drive powered off.")
        else:
            warn("Couldn't power the drive off, but it's unmounted, so unplugging is still safe.")
    ok("Safe to unplug the drive now. Plug it back in any time; it mounts automatically.")


def _delayed(what, title):
    """From the web page, stop/restart after 2 s so the page gets the reply first."""
    unit = "pifiles-%s-%d" % (what, int(time.time()))
    code, _ = run(["systemd-run", "--quiet", "--collect", "--unit=" + unit, "--on-active=2",
                   "/bin/systemctl", what, APP_UNIT])
    if code != 0:
        raise Fail("Couldn't schedule the %s." % title)
    ok("%s in 2 seconds." % title)


def a_start():
    if app_active():
        ok("The app is already running.")
        return
    code, _ = run(["systemctl", "start", APP_UNIT])
    time.sleep(1.5)
    if code != 0 or (not DRY and not app_active()):
        run(["journalctl", "-u", APP_UNIT, "-n", "15", "--no-pager", "-o", "cat"])
        raise Fail("The app didn't start. The log above shows why.")
    ok("App started: " + (PUBLIC_URL or "http://%s:%s" % (ts_name(), PORT)))


def a_stop():
    if not app_active():
        ok("The app is already stopped.")
        return
    if WEB:
        return _delayed("stop", "Stopping the app")
    run(["systemctl", "stop", APP_UNIT])
    ok("App stopped. Start it again with: pifiles-ctl start")


def a_restart():
    if WEB:
        return _delayed("restart", "Restarting the app")
    run(["systemctl", "restart", APP_UNIT])
    time.sleep(1.5)
    if not DRY and not app_active():
        raise Fail("The app didn't come back up. See: pifiles-ctl applog")
    ok("App restarted.")


def a_off():
    a_eject(stop_app_if_busy=True)
    if app_active() or DRY:
        if WEB:
            _delayed("stop", "Stopping the app")
        else:
            run(["systemctl", "stop", APP_UNIT])
            ok("App stopped.")
    ok("Everything is off. To turn it back on: plug the drive in, then run: pifiles-ctl start")


def a_boot(on):
    run(["systemctl", "enable" if on else "disable", APP_UNIT])
    ok("The app will %sstart automatically at boot." % ("" if on else "NOT "))


def a_backup():
    if not os.path.exists(BACKUP_BIN):
        raise Fail("No backup is set up. Re-run setup-pifiles.sh with --keep-data --backup-dir /path/on/other/drive")
    if not mounted_source() and not DRY:
        raise Fail("The drive isn't mounted, so there's nothing to back up.")
    if WEB:
        code, out = run(["systemd-run", "--quiet", "--collect", "--unit=pifiles-backup-now",
                         "/bin/sh", "-c", "%s >> %s 2>&1" % (BACKUP_BIN, BACKUP_LOG)])
        if code != 0:
            raise Fail("A backup is already running." if "already" in out.lower() else "Couldn't start the backup.")
        ok("Backup started in the background. Its result shows under Backup when it's done.")
        return
    code, _ = run("%s 2>&1 | tee -a %s" % (BACKUP_BIN, BACKUP_LOG))
    if code != 0:
        raise Fail("The backup failed. See the output above.")
    ok("Backup finished.")


def a_passwd():
    if WEB:
        raise Fail("Change the password on the Pi: sudo pifiles-passwd")
    say("$ " + PASSWD_BIN)
    if DRY:
        return
    if subprocess.call([PASSWD_BIN]) != 0:
        raise Fail("Password not changed.")


def a_log(n=200):
    lines = []
    for path in (LOG_FILE + ".1", LOG_FILE):
        try:
            with open(path, errors="replace") as f:
                lines.extend(f.read().splitlines())
        except OSError:
            pass
    lines = lines[-n:]
    print("\n".join(lines) if lines else "(the log is empty: no actions yet)", flush=True)


def a_applog(n=150):
    out = quiet(["journalctl", "-u", APP_UNIT, "-n", str(n), "--no-pager", "-o", "short-iso"])
    print(out or "(no app log entries)", flush=True)


# Runs as the app user (who owns the database), never as root: a root-owned
# -shm/-wal side file would stop the app from opening its own database.
# mode=ro: this never changes anything.
DB_REPORT = r"""
import os, sqlite3, sys, time
path = sys.argv[1]
c = sqlite3.connect("file:%s?mode=ro" % path, uri=True, timeout=5)
print("Schema version : %d" % c.execute("PRAGMA user_version").fetchone()[0])
print("Journal mode   : %s" % c.execute("PRAGMA journal_mode").fetchone()[0])
print()
print("  %-16s %8s" % ("table", "rows"))
for (t,) in c.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"):
    print("  %-16s %8d" % (t, c.execute('SELECT COUNT(*) FROM "%s"' % t.replace('"', '""')).fetchone()[0]))
now = time.time()
print("  (%d session(s) still valid)" % c.execute("SELECT COUNT(*) FROM sessions WHERE expires > ?", (now,)).fetchone()[0])
print()
print("Last 10 file events:")
rows = c.execute("SELECT ts, action, path, new_path, ip, ts_login FROM file_events ORDER BY id DESC LIMIT 10").fetchall()
for ts, action, p, new, ip, who in rows:
    print("  %s  %-8s /%s%s  %s%s" % (time.strftime("%Y-%m-%d %H:%M", time.localtime(ts)), action, p,
                                       " -> /" + new if new else "", ip, " (" + who + ")" if who else ""))
if not rows:
    print("  (none yet)")
"""


def a_db():
    size = db_size()
    if size is None:
        raise Fail("No database at %s yet. It is created when the app starts." % DB_PATH)
    print("Database       : %s (%s, on the microSD)" % (DB_PATH, human(size)))
    cmd = [sys.executable, "-I", "-c", DB_REPORT, DB_PATH]
    if os.geteuid() == 0 and APP_USER and APP_USER != "root":
        cmd = ["runuser", "-u", APP_USER, "--"] + cmd
    print(c("2", "$ %spython3 -I -c <read-only report> %s" % (
        "runuser -u " + APP_USER + " -- " if cmd[0] == "runuser" else "", DB_PATH)), flush=True)
    if DRY:
        return
    if subprocess.call(cmd) != 0:
        raise Fail("Couldn't read the database.")


ACTIONS = {
    "mount": ("Mount drive", a_mount),
    "eject": ("Eject drive", a_eject),
    "start": ("Start app", a_start),
    "stop": ("Stop app", a_stop),
    "restart": ("Restart app", a_restart),
    "off": ("Stop app & eject drive", a_off),
    "boot-on": ("Start app at boot", lambda: a_boot(True)),
    "boot-off": ("Don't start app at boot", lambda: a_boot(False)),
    "backup": ("Run backup", a_backup),
    "passwd": ("Change password", a_passwd),
}


def perform(action):
    title, fn = ACTIONS[action]
    header = "[%s] ▶ %s" % (SOURCE, title)
    print(c("1", "▶ " + title) + (c("2", "  (dry run: nothing is changed)") if DRY else ""), flush=True)
    LOG.write(header)
    try:
        fn()
        LOG.write("[%s] ✓ %s: done" % (SOURCE, title))
        return 0
    except Fail as e:
        print(c("31", "✗ " + str(e)), flush=True)
        LOG.write("✗ " + str(e))
        LOG.write("[%s] ✗ %s: failed" % (SOURCE, title))
        return 1
    except KeyboardInterrupt:
        LOG.write("[%s] ✗ %s: cancelled" % (SOURCE, title))
        return 130


# --------------------------------------------------------------------------- #
# Entry points
# --------------------------------------------------------------------------- #
def socket_mode():
    """Called by systemd for each connection from the web app (stdin/stdout = socket)."""
    global SOURCE, COLOR, WEB
    COLOR, WEB = False, True
    line = sys.stdin.readline(200).strip().split()
    action = line[0] if line else ""
    ip = ""
    if len(line) > 1:
        try:
            ip = str(ipaddress.ip_address(line[1]))
        except ValueError:
            ip = ""
    SOURCE = "web" + (" " + ip if ip else "")
    if action not in WEB_ACTIONS:
        print("Action not allowed from the web page.")
        code = 2
    elif action == "status":
        print(json.dumps(status()))
        code = 0
    elif action == "log":
        a_log(300)
        code = 0
    elif action == "applog":
        a_applog(200)
        code = 0
    else:
        code = perform(action)
    print("__EXIT__ %d" % code, flush=True)
    return 0


def as_root():
    if os.geteuid() == 0 or DRY:
        return
    me = os.path.realpath(__file__)
    try:
        os.execvp("sudo", ["sudo", sys.executable, "-I", me] + sys.argv[1:])
    except OSError:
        sys.exit("This needs sudo.")


def menu():
    items = [
        ("1", "mount", "Mount drive"),
        ("2", "eject", "Eject drive (safe to unplug)"),
        ("3", "start", "Start app"),
        ("4", "stop", "Stop app"),
        ("5", "restart", "Restart app"),
        ("6", "off", "Turn everything off (stop app + eject drive)"),
        ("7", "boot", "Start app at boot: on/off"),
        ("8", "backup", "Run backup now"),
        ("9", "passwd", "Change password"),
        ("10", "log", "Show command log"),
        ("11", "applog", "Show app log"),
        ("12", "db", "Database summary (read-only)"),
    ]
    me = os.path.realpath(__file__)
    while True:
        if COLOR:
            print("\033[2J\033[H", end="")
        print(c("1", "  PiFiles control") + c("2", "   (every command is shown and logged)"))
        print(c("2", "  " + "─" * 52))
        st = status()
        print_status(st)
        print()
        for key, action, label in items:
            if action == "boot":
                label = "Start app at boot: " + (c("32", "ON") if st["app_boot"] == "enabled" else c("33", "OFF"))
            print("  %3s) %s" % (key, label))
        print("    q) Quit")
        try:
            choice = input("\n  Choose: ").strip().lower()
        except (EOFError, KeyboardInterrupt):
            print()
            return
        if choice in ("q", "quit", "exit", ""):
            if choice:
                return
            continue
        match = [i for i in items if i[0] == choice]
        if not match:
            continue
        action = match[0][1]
        if action == "boot":
            action = "boot-off" if st["app_boot"] == "enabled" else "boot-on"
        if action in ("eject", "off", "stop"):
            sure = input("  %s. Continue? [y/N] " % {"eject": "Eject the drive",
                                                       "off": "Stop the app and eject the drive",
                                                       "stop": "Stop the app (the web page will go offline)"}[action])
            if sure.strip().lower() != "y":
                continue
        print()
        args = ["sudo", sys.executable, "-I", me] + (["--dry-run"] if DRY else []) + [action]
        if action in ("log", "applog"):
            args.append("80")
        subprocess.call(args)
        try:
            input(c("2", "\n  Press Enter to go back to the menu..."))
        except (EOFError, KeyboardInterrupt):
            print()
            return


def main():
    global DRY, SOURCE
    args = sys.argv[1:]
    if "--socket" in args:
        return socket_mode()
    if "--dry-run" in args:
        DRY = True
        args.remove("--dry-run")
    if not args:
        if not sys.stdin.isatty():
            sys.exit(__doc__)
        return menu()
    action = args[0]
    if action in ("-h", "--help", "help"):
        print(__doc__.strip())
        return 0
    if action == "status":
        st = status()
        if "--json" in args:
            print(json.dumps(st, indent=2))
        else:
            print_status(st)
        return 0
    if action not in ROOT_ACTIONS:
        print("Unknown action '%s'. Run: pifiles-ctl --help" % action)
        return 2
    as_root()
    who = os.environ.get("SUDO_USER") or ("root" if os.geteuid() == 0 else os.environ.get("USER", ""))
    SOURCE = "terminal" + (" " + who if who else "")
    n = int(args[1]) if len(args) > 1 and args[1].isdigit() else None
    if action == "log":
        a_log(n or 200)
        return 0
    if action == "applog":
        a_applog(n or 150)
        return 0
    if action == "db":
        try:
            a_db()
        except Fail as e:
            print(c("31", "✗ " + str(e)))
            return 1
        return 0
    return perform(action)


if __name__ == "__main__":
    sys.exit(main() or 0)
PIFILES_CTL_EOF
sudo chown root:root /usr/local/bin/pifiles-ctl
sudo chmod 755 /usr/local/bin/pifiles-ctl

sudo chown root:root "$APP_DIR/server.py" "$APP_DIR/index.html" "$APP_DIR/doom.html"
sudo chmod 644 "$APP_DIR/server.py" "$APP_DIR/index.html" "$APP_DIR/doom.html"
python3 -m py_compile "$APP_DIR/server.py" 2>/dev/null || python3 -c "import ast,sys; ast.parse(open('$APP_DIR/server.py').read())" \
  || die "The app file looks damaged. Download setup-pifiles.sh again."

sudo tee "$CONF_DIR/pifiles.conf" >/dev/null <<EOF
# PiFiles settings. After editing: sudo systemctl restart pifiles
PIFILES_ROOT=$MOUNT_POINT
PIFILES_PORT=$PORT
PIFILES_HOST=::
PIFILES_REQUIRE_MOUNT=1
# Reverse proxy (Tailscale Serve). Set by the installer.
PIFILES_TRUST_PROXY=1
PIFILES_ALLOWED_USERS=
PIFILES_PUBLIC_URL=
PIFILES_AUTH_FILE=$CONF_DIR/auth.json
PIFILES_USER=$ME
# Database (SQLite, on the microSD) and how long activity history is kept
PIFILES_DB=/var/lib/pifiles/pifiles.db
PIFILES_RETENTION_DAYS=180
# Extra host names allowed in the address bar (comma-separated), if you use any:
PIFILES_EXTRA_HOSTS=
EOF
sudo chown root:"$ME" "$CONF_DIR/pifiles.conf"
sudo chmod 640 "$CONF_DIR/pifiles.conf"

# Password helper: sudo pifiles-passwd
sudo tee /usr/local/bin/pifiles-passwd >/dev/null <<'EOF'
#!/usr/bin/env bash
# Set or change the PiFiles password. Signs out every device.
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
set -a; . /etc/pifiles/pifiles.conf; set +a
python3 -I /opt/pifiles/server.py set-password
chown root:"$PIFILES_USER" "$PIFILES_AUTH_FILE"
chmod 640 "$PIFILES_AUTH_FILE"
echo "Done. Every device has been signed out and needs the new password."
EOF
sudo chmod 755 /usr/local/bin/pifiles-passwd

MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$MOUNT_POINT")"
sudo tee /etc/systemd/system/pifiles.service >/dev/null <<EOF
[Unit]
Description=PiFiles - private file storage web app
After=network-online.target tailscaled.service $MOUNT_UNIT
Wants=network-online.target

[Service]
Type=simple
User=$ME
Group=$ME
EnvironmentFile=$CONF_DIR/pifiles.conf
ExecStart=/usr/bin/python3 -I $APP_DIR/server.py
Restart=always
RestartSec=3
# Sign-in sessions live here, on the microSD
StateDirectory=pifiles
StateDirectoryMode=0700
UMask=0022

# --- Lock-down: the app can write ONLY to the storage drive and its state dir
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=-$MOUNT_POINT
ProtectHome=read-only
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native
CapabilityBoundingSet=
AmbientCapabilities=

[Install]
WantedBy=multi-user.target
EOF
# --- Drive & server controls: the web app (unprivileged) may ask root to run
#     ONLY pifiles-ctl's fixed list of actions, through this private socket.
sudo tee /etc/systemd/system/pifiles-ctl.socket >/dev/null <<UNIT_END
[Unit]
Description=PiFiles drive & server controls (socket)

[Socket]
ListenStream=/run/pifiles-ctl.sock
SocketUser=root
SocketGroup=$ME
SocketMode=0660
Accept=yes
MaxConnections=8

[Install]
WantedBy=sockets.target
UNIT_END
sudo tee /etc/systemd/system/pifiles-ctl@.service >/dev/null <<'UNIT_END'
[Unit]
Description=PiFiles drive & server control action

[Service]
ExecStart=/usr/bin/python3 -I /usr/local/bin/pifiles-ctl --socket
StandardInput=socket
StandardOutput=socket
StandardError=journal
RuntimeMaxSec=300
UNIT_END
sudo touch /var/log/pifiles-ctl.log
sudo chmod 640 /var/log/pifiles-ctl.log

# --- Auto-mount this drive whenever it is plugged in
sudo tee /etc/udev/rules.d/99-pifiles-automount.rules >/dev/null <<RULE_END
# PiFiles: mount the storage drive at $MOUNT_POINT as soon as it is plugged in
ACTION=="add", SUBSYSTEM=="block", ENV{ID_FS_UUID}=="$UUID", TAG+="systemd", ENV{SYSTEMD_WANTS}+="$MOUNT_UNIT"
RULE_END
sudo udevadm control --reload-rules

sudo systemctl daemon-reload
sudo systemctl enable pifiles >/dev/null 2>&1
sudo systemctl enable --now pifiles-ctl.socket >/dev/null 2>&1
ok "Installed to $APP_DIR, settings in $CONF_DIR"
ok "Installed pifiles-ctl (menu + command log) and auto-mount on plug-in"

# =============================================================================
step "6/8  Your PiFiles password"
# =============================================================================
if sudo test -f "$CONF_DIR/auth.json"; then
  ok "A password is already set"
  # shellcheck disable=SC2024  # reads the terminal, not a root-only file
  if confirm "Change it now?"; then sudo /usr/local/bin/pifiles-passwd </dev/tty; fi
else
  info "Choose the password you'll type to open your files. A few random words"
  info "(e.g. 'mango river lamp seven') is strong and easy to remember."
  # shellcheck disable=SC2024  # reads the terminal, not a root-only file
  sudo /usr/local/bin/pifiles-passwd </dev/tty
fi

sudo systemctl restart pifiles
sleep 2
if curl -fsS "http://127.0.0.1:$PORT/api/session" >/dev/null 2>&1; then
  ok "PiFiles is running"
else
  sudo journalctl -u pifiles -n 20 --no-pager | sed 's/^/      /'
  die "PiFiles didn't start. The log above shows why."
fi

# =============================================================================
step "7/8  HTTPS address through a reverse proxy (Tailscale Serve)"
# =============================================================================
TS_DNS="$(ts_json 'd["Self"]["DNSName"].rstrip(".")')"
TS_OWNER="$(ts_json 'd["User"][str(d["Self"]["UserID"])]["LoginName"]')"
if [[ $NO_HTTPS -eq 1 ]]; then
  warn "Skipped (--no-https). PiFiles stays at http://${TS_DNS%%.*}:$PORT over Tailscale."
elif [[ -z $TS_DNS ]]; then
  warn "Couldn't read this Pi's Tailscale name, so HTTPS was skipped. Re-run later with --keep-data."
else
  info "Tailscale Serve will give PiFiles a real HTTPS address and become the ONLY way in."
  info "If a link appears below, open it, turn on HTTPS for your tailnet, and come back;"
  info "the script continues by itself."
  # shellcheck disable=SC2024  # reads the terminal, not a root-only file
  if sudo tailscale serve --bg --https=443 "http://127.0.0.1:$PORT" </dev/tty \
     && sudo tailscale serve status 2>/dev/null | grep -q "127.0.0.1:$PORT"; then
    # Close the direct door: the app now listens only on the Pi itself,
    # so every visit goes through the proxy (HTTPS + Tailscale identity).
    set_conf PIFILES_HOST 127.0.0.1
    set_conf PIFILES_PUBLIC_URL "https://$TS_DNS"
    if [[ -n $TS_OWNER ]]; then
      set_conf PIFILES_ALLOWED_USERS "$TS_OWNER"
      ok "Only the Tailscale account $TS_OWNER can reach PiFiles"
    else
      warn "Couldn't read your Tailscale login, so no account restriction was set (password still required)."
    fi
    sudo systemctl restart pifiles
    sleep 2
    if curl -fsS "http://127.0.0.1:$PORT/api/session" >/dev/null 2>&1; then
      ok "PiFiles is at https://$TS_DNS (the old http://...:$PORT address is closed)"
    else
      sudo journalctl -u pifiles -n 20 --no-pager | sed 's/^/      /'
      die "PiFiles didn't restart behind the proxy. The log above shows why."
    fi
  else
    warn "Couldn't set up HTTPS (was HTTPS left off in the Tailscale admin console?)."
    warn "PiFiles stays at http://${TS_DNS%%.*}:$PORT for now. Re-run with --keep-data to try again."
  fi
fi

# =============================================================================
step "8/8  Nightly backup"
# =============================================================================
if [[ -z $BACKUP_DIR ]]; then
  warn "Skipped (no --backup-dir given)."
  warn "Flash drives fail without warning. Re-run later with --keep-data --backup-dir /path/on/other/drive"
else
  BACKUP_DIR="${BACKUP_DIR%/}"
  [[ $BACKUP_DIR == /* ]] || die "--backup-dir must be an absolute path."
  [[ $BACKUP_DIR != "$MOUNT_POINT" && $BACKUP_DIR != "$MOUNT_POINT"/* ]] || die "--backup-dir can't be inside $MOUNT_POINT (that drive is for your files only)."
  sudo mkdir -p "$BACKUP_DIR"
  [[ "$(stat -c %d "$BACKUP_DIR")" != "$(stat -c %d "$MOUNT_POINT")" ]] \
    || die "--backup-dir is on the same flash drive. A backup must be on a different drive."

  allow_root=0
  if [[ "$(stat -c %d "$BACKUP_DIR")" == "$(stat -c %d /)" ]]; then
    warn "$BACKUP_DIR is on the microSD card (no separate drive mounted there)."
    warn "That works, but it can fill the card and it dies with the Pi."
    if confirm "Use the microSD card for backups anyway?"; then
      allow_root=1
    else
      die "Mount your backup drive first, then re-run with --keep-data --backup-dir ..."
    fi
  fi

  {
    echo '#!/usr/bin/env bash'
    echo '# Nightly backup created by setup-pifiles.sh'
    printf 'SRC=%q\nDEST=%q\nALLOW_ROOT=%q\n' "$MOUNT_POINT" "$BACKUP_DIR" "$allow_root"
    cat <<'EOF'
set -euo pipefail
log() { echo "$(date '+%F %T') $*"; }

mountpoint -q "$SRC" || { log "source $SRC not mounted, skipping"; exit 1; }
[[ -d $DEST ]]       || { log "destination $DEST missing, skipping"; exit 1; }
if [[ $ALLOW_ROOT != 1 && "$(stat -c %d "$DEST")" == "$(stat -c %d /)" ]]; then
  log "backup drive not mounted at $DEST, skipping (won't fill the microSD)"; exit 1
fi

stamp="$(date +%F)"
mkdir -p "$DEST/current" "$DEST/_changed"
# Mirror into current/. Deleted or overwritten files are moved into
# _changed/<date>/ instead of being lost, and kept for 30 days.
rsync -a --delete --exclude 'lost+found' --exclude '.pifiles-upload-*' \
  --backup --backup-dir="$DEST/_changed/$stamp" "$SRC/" "$DEST/current/"
find "$DEST/_changed" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} +
log "backup ok"
EOF
  } | sudo tee /usr/local/bin/pifiles-backup >/dev/null
  sudo chmod 755 /usr/local/bin/pifiles-backup

  echo "30 2 * * * root /usr/local/bin/pifiles-backup >> /var/log/pifiles-backup.log 2>&1" \
    | sudo tee /etc/cron.d/pifiles-backup >/dev/null
  sudo chmod 644 /etc/cron.d/pifiles-backup
  ok "Nightly backup at 2:30 AM: $MOUNT_POINT -> $BACKUP_DIR/current"
  info "Deleted/overwritten files are kept in $BACKUP_DIR/_changed/<date> for 30 days."

  if confirm "Run the first backup now?"; then
    sudo /usr/local/bin/pifiles-backup && ok "First backup done"
  fi
fi

# =============================================================================
step "Done"
# =============================================================================
TS_NAME="$(ts_json 'd["Self"]["DNSName"].split(".")[0]')"
TS_NAME="${TS_NAME:-$(hostname)}"
TS_IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
PUBLIC_URL="$(sudo grep -s '^PIFILES_PUBLIC_URL=' "$CONF_DIR/pifiles.conf" | cut -d= -f2-)"
if [[ -n $PUBLIC_URL ]]; then
  OPEN_LINES="        $PUBLIC_URL
        (secure HTTPS through the reverse proxy; the only way in)"
else
  OPEN_LINES="        http://$TS_NAME:$PORT
        http://${TS_IP:-<tailscale-ip>}:$PORT    (if the name doesn't work)"
fi
cat <<EOF

    ${c_bold}Open PiFiles${c_off} on any device with Tailscale turned on, from any network:

$OPEN_LINES

    Where things live
      Your files     : $MOUNT_POINT  (USB drive $PART, nothing else is stored there)
      App            : $APP_DIR      (microSD)
      Settings       : $CONF_DIR     (microSD)
      Sign-in data   : /var/lib/pifiles  (microSD)
      Reverse proxy  : Tailscale Serve  (check: sudo tailscale serve status)
      Logs           : journalctl -u pifiles

    Controls (every command is shown and logged)
      pifiles-ctl                      open the menu: mount, eject, start/stop, logs...
      In the browser: account menu (top right) > Drive & server, or click the storage bar

    Other commands
      pifiles-ctl eject                safely eject the drive before unplugging
      pifiles-ctl off                  stop the app and eject the drive
      pifiles-ctl start                start the app again
      pifiles-ctl log                  show the command log
      sudo pifiles-passwd              change password (signs out all devices)

    Still to do, in the Tailscale admin console (Machines page):
      - Disable key expiry for this Pi so it doesn't drop off after a few months.

    To update PiFiles later, run this script again with --keep-data.

EOF
