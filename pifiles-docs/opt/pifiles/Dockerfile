# PiFiles web app image. Built on the Pi by setup-pifiles.sh:
#   docker build -t pifiles:<version> /opt/pifiles
# Only the web app runs in here. pifiles-ctl, udev, fstab and Tailscale stay on the host.
#
# The installer passes --build-arg BASE=python:3.12-slim-bookworm@sha256:... to pin the
# base image; re-running the installer rebuilds and picks up a newer pin.
ARG BASE=python:3.12-slim-bookworm
FROM ${BASE}

# The app is stdlib-only: nothing to pip install.
WORKDIR /app
COPY server.py index.html doom.html /app/

# DOOM (optional easter egg, downloaded at install time) is NOT baked in:
# compose bind-mounts /opt/pifiles/doom read-only at /app/doom, so a missing
# download never breaks the build.

# Safe default if someone runs the image by hand; compose sets the real app user.
USER 65534:65534

# -I isolated mode (ignores PYTHON* env vars and the cwd), -u unbuffered so log
# lines reach `journalctl -u pifiles` straight away, -B no .pyc on a read-only rootfs.
CMD ["python3", "-I", "-u", "-B", "/app/server.py"]
