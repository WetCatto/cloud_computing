#!/usr/bin/env bash
# =============================================================================
# local/run-local.sh - run PiFiles on a Mac (or any laptop) as a SIMULATION.
# Nothing here touches disks, needs sudo, or installs anything.
# Everything it creates lives in local/data/ (delete it with: run-local.sh reset).
#
#   local/run-local.sh setup         create local/data and set a password
#   local/run-local.sh python        run with plain python3 (like --no-docker on the Pi)
#   local/run-local.sh docker        build the image and run it with Docker Desktop
#   local/run-local.sh docker-down   stop and remove the Docker containers
#   local/run-local.sh passwd        change the password (signs everyone out)
#   local/run-local.sh smoke         quick checks against the running app
#   local/run-local.sh reset         delete local/data (all simulated files and sign-ins)
#
# Port: PIFILES_LOCAL_PORT (default 8000).  Works with the bash 3.2 that ships on macOS.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$(cd "$HERE/../opt/pifiles" && pwd)"
DATA="$HERE/data"
PORT="${PIFILES_LOCAL_PORT:-8000}"
COMPOSE=(docker compose -f "$HERE/compose.local.yaml")
SOCK_DIR="/tmp/pifiles-local-$(id -u)"   # short path: macOS limits socket paths to 104 chars
SOCK="$SOCK_DIR/ctl.sock"
URL="http://localhost:$PORT"

say()  { printf '==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

have_python() {
  command -v python3 >/dev/null 2>&1 && python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null
}
have_docker() {
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

make_dirs() {
  mkdir -p "$DATA/etc" "$DATA/state" "$DATA/srv"
  chmod 700 "$DATA/state"
  if [[ ! -d $DATA/srv/files && ! -d $DATA/srv/files.ejected ]]; then
    mkdir -p "$DATA/srv/files/Documents" "$DATA/srv/files/Photos"
    printf 'Hello from the simulated USB drive.\n' >"$DATA/srv/files/Documents/welcome.txt"
  fi
}

set_password() {
  if have_python; then
    PIFILES_AUTH_FILE="$DATA/etc/auth.json" python3 -I "$APP/server.py" set-password
  elif have_docker; then
    say "No python3 >= 3.9 found; setting the password inside the Docker image instead."
    export PIFILES_UID PIFILES_GID; PIFILES_UID="$(id -u)"; PIFILES_GID="$(id -g)"
    "${COMPOSE[@]}" build app
    docker run --rm -it -u "$PIFILES_UID:$PIFILES_GID" -e PIFILES_AUTH_FILE=/etc/pifiles/auth.json \
      -v "$DATA/etc:/etc/pifiles" pifiles:local python3 -I /app/server.py set-password
  else
    die "Need python3 (3.9+) or Docker Desktop. On a Mac: xcode-select --install, or install Docker Desktop."
  fi
  chmod 640 "$DATA/etc/auth.json"
}

cmd_setup() {
  make_dirs
  if [[ -f $DATA/etc/auth.json ]]; then
    say "A password is already set (change it with: $0 passwd)"
  else
    say "Choose a password for the local PiFiles (at least 8 characters)."
    set_password
  fi
  say "Ready. Start it with:  $0 python   or   $0 docker"
}

need_setup() { [[ -f $DATA/etc/auth.json ]] || die "Run '$0 setup' first."; }

cmd_python() {
  have_python || die "python3 3.9 or newer is needed (on a Mac: xcode-select --install)."
  need_setup; make_dirs
  mkdir -p "$SOCK_DIR"; chmod 700 "$SOCK_DIR"
  python3 -I -u "$HERE/fake-ctl.py" "$SOCK" "$DATA/srv" &
  CTL_PID=$!
  trap 'kill "$CTL_PID" 2>/dev/null || true; rm -f "$SOCK"' EXIT INT TERM
  say "PiFiles (plain python) at $URL   - press Ctrl+C to stop"
  # Same settings as the Pi's /etc/pifiles/pifiles.conf, pointed at local/data.
  # Loopback is trusted as "the proxy", so you can simulate Tailscale Serve's
  # identity header with curl (see local/README.md).
  env PIFILES_ROOT="$DATA/srv/files" \
      PIFILES_HOST=127.0.0.1 \
      PIFILES_PORT="$PORT" \
      PIFILES_REQUIRE_MOUNT=0 \
      PIFILES_TRUST_PROXY=1 \
      PIFILES_ALLOWED_USERS=you@example.com \
      PIFILES_AUTH_FILE="$DATA/etc/auth.json" \
      PIFILES_STATE_DIR="$DATA/state" \
      PIFILES_DB="$DATA/state/pifiles.db" \
      PIFILES_CTL_SOCKET="$SOCK" \
      python3 -I -u "$APP/server.py"
}

cmd_docker() {
  have_docker || die "Docker isn't running. Start Docker Desktop and try again."
  need_setup; make_dirs
  export PIFILES_UID PIFILES_GID PIFILES_LOCAL_PORT="$PORT"
  PIFILES_UID="$(id -u)"; PIFILES_GID="$(id -g)"
  say "Building and starting PiFiles in Docker at $URL   - press Ctrl+C to stop"
  "${COMPOSE[@]}" up --build --abort-on-container-exit
}

cmd_docker_down() {
  "${COMPOSE[@]}" down
}

cmd_passwd() {
  make_dirs; set_password
  say "Password changed. Every signed-in browser is signed out."
}

cmd_smoke() {
  command -v curl >/dev/null || die "curl is needed."
  local pass=0 fail=0
  check() {  # check NAME EXPECTED_CODE curl-args...
    local name="$1" want="$2"; shift 2
    local got
    got="$(curl -s -o /dev/null -w '%{http_code}' "$@" || true)"
    if [[ $got == "$want" ]]; then printf '  PASS  %-48s %s\n' "$name" "$got"; pass=$((pass+1))
    else printf '  FAIL  %-48s got %s, want %s\n' "$name" "$got" "$want"; fail=$((fail+1)); fi
  }
  say "Checking $URL"
  check "app answers"                             200 "$URL/api/session"
  check "file list needs sign-in"                 401 "$URL/api/list"
  check "changes need the X-PiFiles header (CSRF)" 403 -X POST "$URL/api/mkdir" -d '{}'
  check "unknown Host header refused (rebinding)" 421 -H 'Host: evil.example.com' "$URL/api/session"
  check "activity needs sign-in (v2)"             401 "$URL/api/activity"
  if [[ -n ${PIFILES_PASSWORD:-} ]]; then
    local jar; jar="$(mktemp)"
    check "sign in with PIFILES_PASSWORD"         200 -c "$jar" -H 'X-PiFiles: 1' -H 'Content-Type: application/json' \
          -X POST "$URL/api/login" --data "{\"password\": $(printf '%s' "$PIFILES_PASSWORD" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}"
    check "file list when signed in"              200 -b "$jar" "$URL/api/list"
    check "create a folder"                       201 -b "$jar" -H 'X-PiFiles: 1' -X POST "$URL/api/mkdir" \
          --data '{"path":"","name":"smoke-test"}'
    check "upload a file"                         201 -b "$jar" -H 'X-PiFiles: 1' -X PUT \
          "$URL/api/upload?path=smoke-test&name=hello.txt" --data-binary 'hello'
    check "delete it again"                       200 -b "$jar" -H 'X-PiFiles: 1' -X POST "$URL/api/delete" \
          --data '{"items":["smoke-test"]}'
    check "drive controls answer (fake-ctl)"      200 -b "$jar" "$URL/api/control/status"
    rm -f "$jar"
  else
    echo "  (set PIFILES_PASSWORD=yourpassword to also test sign-in, upload and delete)"
  fi
  echo "  $pass passed, $fail failed"
  [[ $fail -eq 0 ]]
}

cmd_reset() {
  [[ -d $DATA ]] || { say "Nothing to reset."; return; }
  read -r -p "Delete $DATA (simulated files, password, sign-ins)? [y/N] " a
  [[ $a == y || $a == Y ]] || { echo "Cancelled."; return; }
  if have_docker; then "${COMPOSE[@]}" down -v 2>/dev/null || true; fi
  rm -rf "$DATA"
  say "Deleted. Run '$0 setup' to start fresh."
}

case "${1:-}" in
  setup)       cmd_setup ;;
  python)      cmd_python ;;
  docker)      cmd_docker ;;
  docker-down) cmd_docker_down ;;
  passwd)      cmd_passwd ;;
  smoke)       cmd_smoke ;;
  reset)       cmd_reset ;;
  *)           sed -n '2,15p' "$0"; exit 1 ;;
esac
