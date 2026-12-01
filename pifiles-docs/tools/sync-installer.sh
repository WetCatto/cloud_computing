#!/usr/bin/env bash
# =============================================================================
# tools/sync-installer.sh
# Keep home/pi/setup-pifiles.sh (the source of truth that ships to the Pi) in
# step with the extracted app files you actually edit.
#
#   tools/sync-installer.sh           re-embed every extracted file into the installer
#   tools/sync-installer.sh --check   exit 1 if any embedded copy differs (no changes made)
#
# Each file is embedded as a quoted heredoc:  sudo tee ... <<'MARKER' ... MARKER
# The body between those two lines is replaced with the file's exact bytes.
# =============================================================================
set -euo pipefail

cd "$(dirname "$0")/.."
INSTALLER="home/pi/setup-pifiles.sh"

# marker  extracted file
FILES=(
  "PIFILES_SERVER_EOF  opt/pifiles/server.py"
  "PIFILES_HTML_EOF    opt/pifiles/index.html"
  "PIFILES_DOOM_EOF    opt/pifiles/doom.html"
  "PIFILES_CTL_EOF     usr/local/bin/pifiles-ctl"
)

CHECK=0
case "${1:-}" in
  --check) CHECK=1 ;;
  "") ;;
  -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
  *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
esac

extract() {  # extract MARKER : print the embedded body
  awk -v m="$1" '
    !inside && index($0, "<<\047" m "\047") && substr($0, length($0) - length(m) - 1) == "\047" m "\047" { inside = 1; next }
    inside && $0 == m { exit }
    inside { print }
  ' "$INSTALLER"
}

embed() {  # embed MARKER FILE : print the installer with that body replaced
  awk -v m="$1" -v f="$2" '
    !inside && index($0, "<<\047" m "\047") && substr($0, length($0) - length(m) - 1) == "\047" m "\047" {
      print
      while ((getline line < f) > 0) print line
      close(f); inside = 1; found = 1; next
    }
    inside && $0 == m { inside = 0 }
    !inside { print }
    END { if (!found) exit 3 }
  ' "$INSTALLER"
}

tmp="$(mktemp)"; trap 'rm -f "$tmp" "$tmp.new"' EXIT
drift=0
for entry in "${FILES[@]}"; do
  read -r marker file <<<"$entry"
  [[ -f $file ]] || { echo "missing: $file" >&2; exit 1; }
  if ! grep -qF "<<'$marker'" "$INSTALLER"; then
    echo "marker <<'$marker' not found in $INSTALLER" >&2; exit 1
  fi
  # A heredoc can only hold a file that ends with a newline and never contains the marker line.
  [[ -z "$(tail -c1 "$file")" ]] || { echo "$file must end with a newline" >&2; exit 1; }
  ! grep -qx "$marker" "$file" || { echo "$file contains the line $marker" >&2; exit 1; }

  if [[ $CHECK -eq 1 ]]; then
    extract "$marker" >"$tmp"
    if cmp -s "$tmp" "$file"; then
      echo "ok      $file"
    else
      echo "DRIFT   $file  (embedded copy in $INSTALLER differs)"
      drift=1
    fi
  else
    embed "$marker" "$file" >"$tmp.new"
    if cmp -s "$tmp.new" "$INSTALLER"; then
      echo "same    $file"
    else
      cat "$tmp.new" >"$INSTALLER"   # keep the installer's inode and mode
      echo "synced  $file"
    fi
  fi
done

if [[ $CHECK -eq 1 ]]; then
  if [[ $drift -eq 1 ]]; then
    echo "Run tools/sync-installer.sh to re-embed." >&2
    exit 1
  fi
  echo "Installer matches every extracted file."
fi
