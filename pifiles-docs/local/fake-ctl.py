#!/usr/bin/env python3
"""
fake-ctl.py - LOCAL SIMULATION ONLY. Never installed on the Pi.

Stands in for the real pifiles-ctl socket service (which runs as root under
systemd on the Pi) so the "Drive & server" page works on a Mac or laptop.

It speaks the same protocol as /usr/local/bin/pifiles-ctl --socket:
  request : one line  "<action> <ip>\n"
  reply   : text output, then a last line "__EXIT__ <code>"
and accepts the same fixed list of web actions. Anything else is refused,
exactly like the real tool.

The "USB drive" is a folder. Eject renames  <srv>/files -> <srv>/files.ejected
so the app sees the drive disappear; mount renames it back. Stop / restart /
off / backup only print the commands the real tool would run.

Usage: fake-ctl.py SOCKET_PATH SRV_DIR
"""

import datetime
import json
import os
import shutil
import socket
import sys
import threading

WEB_ACTIONS = {"status", "mount", "eject", "off", "stop", "restart", "backup", "log", "applog"}

SOCK, SRV = sys.argv[1], os.path.abspath(sys.argv[2])
FILES, EJECTED = os.path.join(SRV, "files"), os.path.join(SRV, "files.ejected")
LOG = []
LOCK = threading.Lock()


def log(line):
    with LOCK:
        LOG.append("%s %s" % (datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), line))
        del LOG[:-300]


def status():
    mounted = os.path.isdir(FILES)
    st = {
        "root": "/srv/files", "configured": True, "present": True,
        "device": "/dev/sda1 (simulated)", "mounted": mounted,
        "mounted_from": "/dev/sda1" if mounted else None,
        "model": "Simulated USB drive", "disk": "sda",
        "total": None, "free": None, "used": None,
        "app": "active", "app_boot": "enabled",
        "backup_configured": False, "backup_last": "",
        "host": "pifiles-local", "port": os.environ.get("PIFILES_PORT", "8000"),
        "url": "", "simulated": True,
    }
    if mounted:
        du = shutil.disk_usage(FILES)
        st.update(total=du.total, free=du.free, used=du.total - du.free)
    return st


def act(action, src, out):
    def say(t):
        out.append(t)
        log(t)

    def would(cmd):
        say("$ " + cmd + "    (simulated: not run)")

    log("[%s] > %s" % (src, action))
    if action == "mount":
        if os.path.isdir(FILES):
            say("Already mounted at /srv/files.")
        elif os.path.isdir(EJECTED):
            would("mount /srv/files")
            os.rename(EJECTED, FILES)
            say("Mounted at /srv/files. Your files are available.")
        else:
            say("Drive not detected.")
            return 1
    elif action in ("eject", "off"):
        if os.path.isdir(FILES):
            would("sync")
            would("umount /srv/files")
            os.rename(FILES, EJECTED)
            say("Unmounted. Your files stay on the drive.")
            would("udisksctl power-off -b /dev/sda")
            say("Safe to unplug the drive now.")
        else:
            say("The drive isn't mounted.")
        if action == "off":
            would("systemctl stop pifiles.service")
            say("(The simulated app keeps running so you can keep testing.)")
    elif action in ("stop", "restart"):
        would("systemd-run --on-active=2 /bin/systemctl %s pifiles.service" % action)
        say("(Simulated: the local app is not %s.)" % ("stopped" if action == "stop" else "restarted"))
    elif action == "backup":
        say("No backup is set up. (Simulation)")
        return 1
    log("[%s] done: %s" % (src, action))
    return 0


def handle(conn):
    with conn:
        f = conn.makefile("rwb")
        parts = f.readline(200).decode("utf-8", "replace").split()
        action = parts[0] if parts else ""
        src = "web " + parts[1] if len(parts) > 1 else "web"
        out, code = [], 0
        if action not in WEB_ACTIONS:
            out.append("Action not allowed from the web page.")
            code = 2
        elif action == "status":
            out.append(json.dumps(status()))
        elif action == "log":
            with LOCK:
                out.append("\n".join(LOG) or "(the log is empty: no actions yet)")
        elif action == "applog":
            out.append("(Simulation: the app log is in the terminal where you started PiFiles,\n"
                       " or `docker compose -f local/compose.local.yaml logs app`.)")
        else:
            try:
                code = act(action, src, out)
            except OSError as e:
                out.append("Error: %s" % e)
                code = 1
        f.write(("\n".join(out) + "\n__EXIT__ %d\n" % code).encode())
        f.flush()


def main():
    os.makedirs(os.path.dirname(SOCK) or ".", exist_ok=True)
    try:
        os.unlink(SOCK)
    except FileNotFoundError:
        pass
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(SOCK)
    gid = os.environ.get("FAKE_CTL_GID")
    if gid:  # like the real socket: owner root, group = app user, mode 660
        os.chown(SOCK, 0, int(gid))
        os.chmod(SOCK, 0o660)
    else:
        os.chmod(SOCK, 0o600)
    s.listen(8)
    print("fake-ctl: listening on %s (drive folder %s)" % (SOCK, FILES), flush=True)
    while True:
        conn, _ = s.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
