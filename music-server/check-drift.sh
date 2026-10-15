#!/bin/bash
# Compare every file setup.sh deploys against what is actually on the Pi.
# Run from a dev machine (not the Pi), from anywhere in this repo. Read-only.
#
# Why: people fix things on the Pi by hand and forget to commit them. Then the
# repo is not what's running, and the next setup.sh run silently undoes the
# fix (found 2026-10-15: mopidy.conf's audio pipeline had been hand-edited).
#
# Usage: ./check-drift.sh [user@host] [-v]     (default pi@192.168.1.186)
#        -v  print the full diff for each drifted file
# Exit code: 0 = no drift (comment-only differences allowed), 1 = drift or
# missing files, 2 = can't reach the Pi.
#
# When a file drifts, decide which side is right:
#   Pi is right   -> copy it into the repo and commit (scp host:/path music-server/file)
#   repo is right -> re-run setup.sh on the Pi, or install just that file
# Never leave it drifted.

set -u

HOST="pi@192.168.1.186"
VERBOSE=0
for a in "$@"; do
  case "$a" in
    -v) VERBOSE=1 ;;
    *) HOST="$a" ;;
  esac
done

DIR="$(cd "$(dirname "$0")" && pwd)"
# Must match C50BT_MAC in setup.sh — it's substituted into some files on install
MAC=$(sed -nE 's/^C50BT_MAC="([^"]+)"/\1/p' "$DIR/setup.sh")

# repo file | deployed path | transform setup.sh applies (none|mac|iris)
MAP="
mopidy.conf|/etc/mopidy/mopidy.conf|none
asound.conf|/etc/asound.conf|mac
raspotify.conf|/etc/raspotify/conf|none
raspotify-override.conf|/etc/systemd/system/raspotify.service.d/override.conf|none
bluealsa-override.conf|/etc/systemd/system/bluealsa.service.d/override.conf|none
bt-auto-connect.service|/etc/systemd/system/bt-auto-connect.service|mac
bt-softvol-init.service|/etc/systemd/system/bt-softvol-init.service|none
mopidy-pipeline-watchdog.sh|/usr/local/bin/mopidy-pipeline-watchdog.sh|mac
mopidy-pipeline-watchdog.service|/etc/systemd/system/mopidy-pipeline-watchdog.service|none
mopidy-spotify-login-watchdog.sh|/usr/local/bin/mopidy-spotify-login-watchdog.sh|none
mopidy-spotify-login-watchdog.service|/etc/systemd/system/mopidy-spotify-login-watchdog.service|none
healthcheck.sh|/usr/local/bin/music-server-healthcheck|none
prefer-ethernet.sh|/etc/NetworkManager/dispatcher.d/99-prefer-ethernet|none
mopidy-iris-sudoers|/etc/sudoers.d/mopidy-iris|iris
mopidy_bandcamp_cache.py|@BANDCAMP@/_cache.py|none
"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Python package paths move with the Python version, so resolve them on the Pi
# (same approach as setup.sh).
paths=$(ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST" '
  echo "BANDCAMP=$(python3 -c "import mopidy_bandcamp, os; print(os.path.dirname(mopidy_bandcamp.__file__))" 2>/dev/null)"
  echo "IRIS=$(python3 -c "import mopidy_iris, os; print(os.path.join(os.path.dirname(mopidy_iris.__file__), \"system.sh\"))" 2>/dev/null)"
') || { echo "Can't reach $HOST over SSH" >&2; exit 2; }
BANDCAMP=$(echo "$paths" | sed -n 's/^BANDCAMP=//p')
IRIS=$(echo "$paths" | sed -n 's/^IRIS=//p')

remote_paths=()
while IFS='|' read -r _ remote _; do
  [ -n "$remote" ] && remote_paths+=("${remote/@BANDCAMP@/$BANDCAMP}")
done <<< "$MAP"

# One SSH round-trip: tar up every deployed file (sudo, some are root-only)
ssh -o BatchMode=yes "$HOST" "sudo -n tar cf - --ignore-failed-read ${remote_paths[*]} 2>/dev/null" \
  | tar xf - -C "$TMP" 2>/dev/null

# Settings only: drop comment and blank lines, so a comment-only difference
# isn't reported as real drift.
strip() { grep -vE '^[[:space:]]*(#|$)' "$1"; }

drift=0
comments=0
printf "Comparing repo against %s (MAC %s)\n\n" "$HOST" "$MAC"
while IFS='|' read -r local remote transform; do
  [ -z "$local" ] && continue
  remote="${remote/@BANDCAMP@/$BANDCAMP}"
  deployed="$TMP$remote"
  expected="$TMP/.expected.$local"
  case "$transform" in
    mac)  sed "s/XX:XX:XX:XX:XX:XX/$MAC/g; s/AE:EC:81:96:06:B7/$MAC/g" "$DIR/$local" > "$expected" ;;
    iris) sed "s|/usr/local/lib/python3.13/dist-packages/mopidy_iris/system.sh|$IRIS|" "$DIR/$local" > "$expected" ;;
    *)    cp "$DIR/$local" "$expected" ;;
  esac

  if [ ! -f "$deployed" ]; then
    printf "  \033[31mMISSING\033[0m  %-40s %s\n" "$local" "$remote"
    drift=1
  elif diff -q "$expected" "$deployed" >/dev/null; then
    printf "  \033[32mSAME\033[0m     %-40s %s\n" "$local" "$remote"
  elif diff -q <(strip "$expected") <(strip "$deployed") >/dev/null; then
    printf "  \033[36mCOMMENTS\033[0m %-40s %s  (comments differ only; harmless)\n" "$local" "$remote"
    comments=1
  else
    printf "  \033[33mDRIFT\033[0m    %-40s %s\n" "$local" "$remote"
    drift=1
    if [ "$VERBOSE" = 1 ]; then
      diff -u --label "repo/$local" --label "pi:$remote" "$expected" "$deployed" | sed 's/^/      /'
    fi
  fi
done <<< "$MAP"

echo
if [ "$drift" = 0 ]; then
  echo "No drift: the Pi runs what's in the repo."
  [ "$comments" = 1 ] && echo "(Some deployed files have stale comments. Re-deploy them when convenient.)"
else
  echo "Drift found. Re-run with -v to see diffs. See the header of this script for how to resolve it."
fi
exit "$drift"
