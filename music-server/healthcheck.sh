#!/bin/bash
# One-shot status report for the music server stack: services, resources,
# Bluetooth, caches, and a *live* Spotify auth probe (service "active" does
# not mean Spotify lookups actually work — see mopidy-spotify-login-watchdog.sh
# for why). Replaces the usual routine of SSHing in and running a dozen
# separate systemctl/journalctl/curl commands by hand.
#
# Usage: ./healthcheck.sh          (run on the Pi, or `ssh pi@host bash -s < healthcheck.sh`)
#        ./healthcheck.sh --history [HOURS]   (default 24; for "music felt laggy earlier")
#        ssh pi@host bash -s -- --history 48 < healthcheck.sh
#        ./healthcheck.sh --speed [SECONDS]   (default 20; "is it stuttering right now?")
# Exit code: 0 if everything passed, 1 if anything failed.
# --history is a report only: it always exits 0.
#
# Every WARN/FAIL is followed by a "next:" line saying what to do about it.
# The full decision tree is "Debugging runbook" in rpi-music-server.md.

set -u

RPC_URL="http://localhost:6680/mopidy/rpc"
FAIL_COUNT=0

pass() { printf "  \033[32mOK\033[0m    %s\n" "$1"; }
warn() { printf "  \033[33mWARN\033[0m  %s\n" "$1"; }
fail() { printf "  \033[31mFAIL\033[0m  %s\n" "$1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
hint() { printf "        next: %s\n" "$1"; }

# Mopidy JSON-RPC (same helpers as mopidy-pipeline-watchdog.sh)
rpc() {
  curl -s -m 5 -X POST "$RPC_URL" -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\"}"
}
rpc_result() { rpc "$1" | sed -nE 's/.*"result":"?([^",}]*)"?.*/\1/p'; }
current_track() { rpc core.playback.get_current_track | grep -oE '"uri":"[^"]+"' | head -1 | cut -d'"' -f4; }

# Summarise mopidy-watchdog log lines (from mopidy-pipeline-watchdog.sh) given
# on stdin as `journalctl -o short-iso` output. Understands both the current
# key=value format and the pre-2026-10-15 "restarting playback (fix N/3)" one.
watchdog_summary() {
  local wd faults
  wd=$(cat)
  faults=$(echo "$wd" | grep -E "event=error|event=give-up|restarting|fix [0-9]/")
  if [ -z "$faults" ]; then
    pass "no watchdog fixes"
    return
  fi
  warn "$(echo "$faults" | wc -l) fault(s) the watchdog had to fix; per hour:"
  echo "$faults" | awk '{print substr($1,1,13)":00"}' | sort | uniq -c | sed 's/^/    /'

  echo "  by action:"
  echo "$faults" | grep -oE "action=[^ ]+|event=give-up|fix [0-9]/[0-9]" | sort | uniq -c | sed 's/^/    /'

  local rec stuck give
  rec=$(echo "$wd" | grep -c "result=recovered")
  stuck=$(echo "$wd" | grep -c "result=still-stuck")
  give=$(echo "$wd" | grep -c "event=give-up")
  if (( rec + stuck > 0 )); then
    echo "  outcome 13s after each fix: recovered=$rec still-stuck=$stuck"
  fi

  local sources
  sources=$(echo "$faults" | grep -oE "track=[a-z]+:" | sort | uniq -c)
  [ -n "$sources" ] && { echo "  playing when it broke (by source):"; echo "$sources" | sed 's/^/    /'; }

  # Median gap between faults. ~2.5-6 min = once per song, which means the BT
  # link stalls at track changes rather than random network trouble.
  local gap
  gap=$(echo "$faults" | awk '{print $1}' | while read -r t; do date -d "$t" +%s; done | \
    awk 'NR>1{print $1-p} {p=$1}' | sort -n | awk '{a[NR]=$1} END{if(NR) print a[int((NR+1)/2)]}')
  [ -n "$gap" ] && echo "  median gap between faults: ${gap}s"

  echo "  most recent:"
  echo "$wd" | tail -4 | cut -c1-200 | sed 's/^/    /'

  if (( give > 0 )); then
    hint "watchdog gave up $give time(s) — every tier failed. Check [Bluetooth] below; power-cycle the speaker; see runbook step 4"
  elif [ -n "$gap" ] && (( gap >= 150 && gap <= 360 )) && (( $(echo "$faults" | wc -l) >= 4 )); then
    hint "faults recur about once per song: BT link stalling at track changes. If still-stuck is high, power-cycle the speaker; see runbook step 3"
  elif (( stuck > rec )); then
    hint "most fixes didn't take. Run 'sudo systemctl restart bluealsa mopidy' and see runbook step 4"
  else
    hint "fixes are working; only act if it keeps happening (runbook step 3)"
  fi
}


# Is music actually playing at real speed? Compares how far Mopidy's play
# position moved against wall-clock time over a sample. When the BT link
# can't carry the stream, alsasink blocks and position falls behind: on
# 2026-10-15 it ran at 68% (242 kbps sent over BT vs the 328 kbps SBC needs),
# heard as a stutter every few seconds, and a reboot restored 100%/345 kbps.
# Also reports BT throughput from the adapter's TX byte counter.
playback_speed() {
  local secs="$1" state t0 t1 p0 p1 u0 u1 b0 b1 have_tx=0
  state=$(rpc_result core.playback.get_state)
  if [ "$state" != "playing" ]; then
    pass "skipped: Mopidy is '$state', not playing (Spotify Connect via Raspotify isn't measured)"
    return
  fi
  tx_bytes() { hciconfig hci0 2>/dev/null | sed -nE 's/.*TX bytes:(-?[0-9]+).*/\1/p'; }
  b0=$(tx_bytes); [ -n "$b0" ] && have_tx=1
  u0=$(current_track); p0=$(rpc_result core.playback.get_time_position); t0=$(date +%s.%N)
  sleep "$secs"
  b1=$(tx_bytes); u1=$(current_track); p1=$(rpc_result core.playback.get_time_position); t1=$(date +%s.%N)

  if [ "$u0" != "$u1" ] || ! [[ "$p0" =~ ^[0-9]+$ && "$p1" =~ ^[0-9]+$ ]]; then
    warn "track changed or Mopidy didn't answer during the sample; can't measure"
    hint "re-run: --speed $secs"
    return
  fi

  local pct kbps="" need msg
  pct=$(awk -v p=$((p1 - p0)) -v a="$t0" -v b="$t1" 'BEGIN{printf "%.0f", p / 10 / (b - a)}')
  # TX counter is a signed 32-bit value that wraps; mask the difference
  (( have_tx )) && kbps=$(awk -v d=$(( (b1 - b0) & 0xFFFFFFFF )) -v a="$t0" -v b="$t1" 'BEGIN{printf "%.0f", d * 8 / (b - a) / 1000}')
  need=$(journalctl -u bluealsa -b --no-pager -o cat 2>/dev/null | sed -nE 's/.*SBC setup:.*=> ([0-9]+) bps.*/\1/p' | tail -1)
  [ -n "$need" ] && need=$((need / 1000))

  if ! [[ "$pct" =~ ^[0-9]+$ ]]; then
    warn "couldn't compute playback speed (p0=$p0 p1=$p1)"
    hint "re-run: --speed $secs"
    return
  fi

  msg="music played at ${pct}% of real time over ${secs}s"
  [ -n "$kbps" ] && msg="$msg; BT sent ${kbps} kbps"
  [ -n "$need" ] && msg="$msg (codec needs ~${need})"

  if (( pct >= 95 )); then
    pass "$msg"
  elif (( pct >= 80 )); then
    warn "$msg"
    hint "slightly behind: re-run to confirm; if it stays under 95%, see runbook step 7"
  else
    fail "$msg"
    hint "stuttering: the BT link can't keep up. Reconnect the speaker, then reboot if still slow (runbook step 7)"
  fi
}

# --history: look back over the last N hours for the things that cause lag.
# The normal check only scans 15 minutes, so a bad afternoon is invisible by
# the time you notice it.
history_report() {
  local hours="$1" since
  since="${hours} hours ago"
  echo "=== Music Server History — last ${hours}h — $(date) ==="

  echo
  echo "[Watchdog fixes (each = playback was broken and got kicked)]"
  journalctl -t mopidy-watchdog --since "$since" --no-pager -o short-iso 2>/dev/null | \
    grep -v -- "-- No entries --" | watchdog_summary

  echo
  echo "[Mopidy errors]"
  local errs
  errs=$(journalctl -u mopidy --since "$since" --no-pager -o short-iso 2>/dev/null | \
    grep -iE "GStreamer error|Not logged in|OAuth token refresh failed|timed out|Traceback")
  if [ -n "$errs" ]; then
    warn "$(echo "$errs" | wc -l) error line(s); by type:"
    echo "$errs" | sed -E 's/^[^ ]+ [^ ]+ mopidy\[[0-9]+\]: //; s/^[0-9:]+ +[A-Z]+ +//' | \
      cut -c1-70 | sort | uniq -c | sort -rn | head -5 | sed 's/^/    /'
    echo "$errs" | grep -q "Not logged in" && hint "Spotify login dropped: the login watchdog restarts Mopidy for this; if it persists see 'Spotify not logged in' in the doc"
    echo "$errs" | grep -q "GStreamer error" && hint "GStreamer errors are what the watchdog reacts to; read [Watchdog fixes] above for the pattern"
  else
    pass "no known Mopidy errors"
  fi

  echo
  echo "[Bluetooth drops]"
  local bt
  bt=$(journalctl -u bluetooth -u bt-auto-connect --since "$since" --no-pager -o short-iso 2>/dev/null | \
    grep -iE "disconnect|connection timeout|failed to connect")
  if [ -n "$bt" ]; then
    warn "$(echo "$bt" | wc -l) disconnect/failed-connect line(s); latest:"
    echo "$bt" | tail -3 | cut -c1-120 | sed 's/^/    /'
    hint "speaker link is dropping: move the Pi and speaker closer, check speaker battery/power"
  else
    pass "no Bluetooth drops"
  fi
  local rssi
  rssi=$(bluetoothctl info 2>/dev/null | grep -m1 RSSI)
  [ -n "$rssi" ] && echo "  current link: $rssi (closer to 0 = stronger; below about -80 is weak)"

  echo
  echo "[Speed to the streaming services — right now]"
  local svc url t
  for svc in "bandcamp https://bandcamp.com" "spotify https://api.spotify.com"; do
    set -- $svc
    t=$(curl -s -o /dev/null -m 10 -w "%{time_total}" "$2" 2>/dev/null)
    if [ -z "$t" ] || [ "$t" = "0.000000" ]; then
      fail "$1: no response"
    elif awk "BEGIN{exit !($t > 2)}"; then
      warn "$1: ${t}s (slow; under 1s is normal)"
      hint "internet or $1 is slow right now; tracks from it will start slowly. Not a Pi problem"
    else
      pass "$1: ${t}s"
    fi
  done
  local loss
  loss=$(ping -c5 -q 8.8.8.8 2>/dev/null | grep -oE "[0-9.]+% packet loss")
  if [ -z "$loss" ]; then
    fail "internet ping: no reply"
  elif [ "${loss%%%*}" != "0" ]; then
    warn "internet ping: $loss"
  else
    pass "internet ping: 0% packet loss"
  fi

  echo
  echo "[Pi pressure — right now]"
  echo "  load: $(cut -d' ' -f1-3 /proc/loadavg)   swap used: $(free -m | awk '/^Swap:/{print $3}')MiB   temp: $(vcgencmd measure_temp 2>/dev/null | cut -d= -f2)"
  if command -v vcgencmd &>/dev/null; then
    local th
    th=$(vcgencmd get_throttled | cut -d= -f2)
    # Bits 16-19 = "has happened since boot"; the live check only sees bits 0-3.
    if [ "$th" = "0x0" ]; then pass "throttling since boot: none"; else warn "throttling flags since boot: $th"; fi
  fi
  echo "  disk: $(df -Ph / | awk 'NR==2{print $5" used, "$4" free"}')"
}

case "${1:-}" in
  --speed)
    secs="${2:-20}"
    case "$secs" in ''|*[!0-9]*) echo "usage: $0 --speed [SECONDS]" >&2; exit 2;; esac
    echo "=== Playback speed — ${secs}s sample — $(date) ==="
    playback_speed "$secs"
    (( FAIL_COUNT == 0 ))
    exit $?
    ;;
  --history)
    hours="${2:-24}"
    case "$hours" in ''|*[!0-9]*) echo "usage: $0 --history [HOURS]" >&2; exit 2;; esac
    history_report "$hours"
    exit 0
    ;;
  "") ;;
  *) echo "usage: $0 [--history [HOURS] | --speed [SECONDS]]" >&2; exit 2 ;;
esac

echo "=== Music Server Health Check — $(date) ==="

echo
echo "[Services]"
for s in mopidy raspotify bluealsa bluetooth mopidy-pipeline-watchdog mopidy-spotify-login-watchdog; do
  if ! systemctl list-unit-files "${s}.service" 2>/dev/null | grep -q "$s"; then
    warn "$s: not installed"
    continue
  fi
  active=$(systemctl is-active "$s" 2>&1)
  enabled=$(systemctl is-enabled "$s" 2>&1)
  if [ "$active" = "active" ]; then
    pass "$s: active ($enabled)"
  else
    fail "$s: $active ($enabled)"
    hint "sudo systemctl restart $s; then journalctl -u $s -n 50 for why it stopped"
  fi
done

echo
echo "[Resources]"
read -r mem_total mem_avail < <(free -m | awk '/^Mem:/{print $2, $7}')
if [ "$mem_avail" -lt 50 ]; then
  fail "Memory: ${mem_avail}MiB available of ${mem_total}MiB (low)"
  hint "top -o %MEM to find the hog; see 'Audio is choppy' in the doc"
else
  pass "Memory: ${mem_avail}MiB available of ${mem_total}MiB"
fi

disk_pct=$(df -P / | awk 'NR==2{gsub("%","",$5); print $5}')
disk_avail=$(df -Ph / | awk 'NR==2{print $4}')
if [ "$disk_pct" -ge 95 ]; then
  fail "Disk (/): ${disk_pct}% used, ${disk_avail} free"
  hint "a full disk breaks Mopidy. Biggest user is usually the spotify cache: see [Caches]"
elif [ "$disk_pct" -ge 85 ]; then
  warn "Disk (/): ${disk_pct}% used, ${disk_avail} free"
  hint "not urgent; check [Caches] below, the spotify audio cache is usually most of it"
else
  pass "Disk (/): ${disk_pct}% used, ${disk_avail} free"
fi

if command -v vcgencmd &>/dev/null; then
  throttled=$(vcgencmd get_throttled 2>&1 | cut -d= -f2)
  if [ "$throttled" = "0x0" ]; then
    pass "Power/thermal throttling: none"
  else
    fail "Power/thermal throttling flags set: $throttled (see vcgencmd docs for bit meanings)"
    hint "0x5/0x50005 = under-voltage: use a better power supply. 0x8 = too hot"
  fi
fi

echo
echo "[Bluetooth]"
connected=$(bluetoothctl devices Connected 2>&1)
if [ -n "$connected" ]; then
  pass "Speaker connected: $(echo "$connected" | head -1 | cut -d' ' -f3-)"
else
  fail "No Bluetooth audio device connected"
  hint "turn the speaker on, then: sudo systemctl restart bt-auto-connect (or bluetoothctl connect <MAC>)"
fi

echo
echo "[Caches]"
if [ -d /var/cache/mopidy/spotify ]; then
  spotify_cache_mb=$(sudo du -sm /var/cache/mopidy/spotify 2>/dev/null | cut -f1)
  if [ -z "$spotify_cache_mb" ]; then
    warn "spotify audio cache: could not read size (needs passwordless sudo — check with 'sudo -n true')"
  else
    cap_mb=$(grep -A20 '^\[spotify\]' /etc/mopidy/mopidy.conf 2>/dev/null | grep -m1 '^cache_size' | cut -d= -f2 | tr -d ' ')
    cap_mb=${cap_mb:-8192}
    if [ "$spotify_cache_mb" -ge "$cap_mb" ]; then
      warn "spotify audio cache: ${spotify_cache_mb}MiB (at its ${cap_mb}MiB cap — eating disk space)"
      hint "safe to clear (songs just re-download): sudo systemctl stop mopidy; sudo rm -rf /var/cache/mopidy/spotify/*; sudo systemctl start mopidy"
    else
      pass "spotify audio cache: ${spotify_cache_mb}MiB (cap ${cap_mb}MiB)"
    fi
  fi
fi
if [ -d /var/cache/mopidy/bandcamp ]; then
  bc_cache_mb=$(sudo du -sm /var/cache/mopidy/bandcamp 2>/dev/null | cut -f1)
  if [ -z "$bc_cache_mb" ]; then
    warn "bandcamp cache: could not read size (needs passwordless sudo — check with 'sudo -n true')"
  else
    pass "bandcamp cache: ${bc_cache_mb}MiB"
  fi
fi

echo
echo "[Live Spotify auth check]"
search_result=$(curl -sS -m 8 -X POST -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"core.library.search","params":{"query":{"any":["a"]},"uris":["spotify:"]}}' \
  "$RPC_URL" 2>&1)
if echo "$search_result" | grep -q '"tracks"'; then
  pass "Spotify search returned real results (login OK)"
elif echo "$search_result" | grep -qi "not logged in\|error"; then
  fail "Spotify search failed — backend not logged in. Fix: sudo systemctl restart mopidy"
else
  warn "Could not reach Mopidy RPC at $RPC_URL — is mopidy running?"
  hint "systemctl status mopidy; it takes ~15s to answer after a restart, so retry once"
fi

echo
echo "[Playback speed — 15s sample]  (longer: --speed SECONDS)"
playback_speed 15

echo
echo "[Watchdog fixes — last 6h]  (for longer: --history HOURS)"
journalctl -t mopidy-watchdog --since "6 hours ago" --no-pager -o short-iso 2>/dev/null | \
  grep -v -- "-- No entries --" | watchdog_summary

echo
echo "[Recent errors — last 15 min]"
recent_errors=$(journalctl -u mopidy --since "15 min ago" --no-pager 2>&1 | \
  grep -iE "GStreamer error|Not logged in|OAuth token refresh failed|Password-less access" | \
  sort -u)
if [ -n "$recent_errors" ]; then
  warn "found known error patterns in the last 15 min:"
  echo "$recent_errors" | sed 's/^/    /'
  hint "GStreamer error = audio pipeline stalled (watchdog handles it, see [Watchdog fixes]); Not logged in = Spotify login (login watchdog handles it)"
else
  pass "no known error patterns in the last 15 min"
fi

echo
if [ "$FAIL_COUNT" -eq 0 ]; then
  echo "=== All checks passed ==="
  exit 0
else
  echo "=== $FAIL_COUNT check(s) failed — see FAIL lines above ==="
  exit 1
fi
