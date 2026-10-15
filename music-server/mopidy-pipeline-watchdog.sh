#!/bin/bash
# Watchdog: when Mopidy's gstreamer pipeline emits any "GStreamer error" but
# playback state stays "playing" (no audio out), recover automatically.
#
# The usual trigger is the `watchdog` element in mopidy.conf's output
# pipeline: alsasink blocks forever on a write to BlueALSA after the BT link
# pauses/resumes between tracks, so no buffers flow for 20s. A stop/play only
# rebuilds Mopidy's pipeline against the same stuck BT link, so it tends to
# hang again on the next track change — hence the BT reconnect tier.
#
# Tiered recovery, counting strikes inside a rolling window:
#   strike 1          : stop/play via JSON-RPC (cheap, ~3s gap)
#   strike 2          : stop, reconnect the BT speaker, play (~10s gap)
#   strike 3          : reconnect BT + `systemctl restart mopidy` (~20s gap)
#   strike 4+         : give up and log it (not counted as a strike), so the
#                       window drains and recovery resumes 30 min later
#
# WINDOW_SECONDS must be much longer than one track. With a 5-minute window,
# a fault that recurs once per song (every ~4min) only ever sees one earlier
# strike and loops on tier 1/2 forever without escalating (seen 2026-10-14).
#
# Every log line is `key=value` under tag mopidy-watchdog, so it can be read
# with: journalctl -t mopidy-watchdog
#   event=error  strike=N/3 action=... state=... track=...   (fault seen)
#   event=result strike=N/3 result=recovered|still-stuck     (10s later)
#   event=ignored reason=cooldown                            (fault caused by our own fix)
#   event=give-up                                            (tier 4+)

set -u

RPC_URL="http://localhost:6680/mopidy/rpc"
STATE_FILE="/run/mopidy-watchdog.timestamps"
BT_MAC="${BT_MAC:-AE:EC:81:96:06:B7}"
MAX_FIXES=3
WINDOW_SECONDS=1800
# Errors logged this soon after a fix are side effects of the fix itself
# (pipeline teardown, BT reconnect), not a new fault.
COOLDOWN_SECONDS=20
LAST_FIX_FILE="/run/mopidy-watchdog.last-fix"

log() { logger -t mopidy-watchdog "$*"; }

rpc() {
  curl -s -m 5 -X POST "$RPC_URL" \
    -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\"}"
}

rpc_result() {
  rpc "$1" | sed -nE 's/.*"result":"?([^",}]*)"?.*/\1/p'
}

current_track() {
  rpc core.playback.get_current_track | grep -oE '"uri":"[^"]+"' | head -1 | cut -d'"' -f4
}

bt_reconnect() {
  bluetoothctl disconnect "$BT_MAC" >/dev/null 2>&1
  sleep 2
  local i
  for i in 1 2 3 4 5; do
    bluetoothctl connect "$BT_MAC" >/dev/null 2>&1 && break
    sleep 2
  done
  # Wait for BlueALSA to register the PCM again, or Mopidy's play fails
  for i in $(seq 1 10); do
    bluealsa-cli list-pcms 2>/dev/null | grep -q "${BT_MAC//:/_}" && { log "event=bt-reconnect result=ok"; return 0; }
    sleep 1
  done
  log "event=bt-reconnect result=failed mac=$BT_MAC"
  return 1
}

# After a fix, check that the play position is actually moving.
check_result() {
  local strike="$1" p1 p2
  sleep 10
  p1=$(rpc_result core.playback.get_time_position)
  sleep 3
  p2=$(rpc_result core.playback.get_time_position)
  if [[ "$p1" =~ ^[0-9]+$ && "$p2" =~ ^[0-9]+$ && "$p2" -gt "$p1" ]]; then
    log "event=result strike=$strike result=recovered"
  else
    log "event=result strike=$strike result=still-stuck state=$(rpc_result core.playback.get_state) pos=${p1:-?}->${p2:-?}"
  fi
}

handle_error() {
  local now cutoff recent strike last_fix
  now=$(date +%s)

  last_fix=$(cat "$LAST_FIX_FILE" 2>/dev/null || echo 0)
  if (( now - last_fix < COOLDOWN_SECONDS )); then
    log "event=ignored reason=cooldown seconds_since_fix=$((now - last_fix))"
    return
  fi

  cutoff=$((now - WINDOW_SECONDS))
  touch "$STATE_FILE"
  # Keep only timestamps inside the window
  awk -v c="$cutoff" '$1 > c' "$STATE_FILE" > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
  recent=$(wc -l < "$STATE_FILE")
  strike=$((recent + 1))
  # Give-ups aren't recorded as strikes, so the window drains and recovery
  # resumes 30 min after the last real fix even if the fault keeps recurring.
  (( strike <= MAX_FIXES )) && echo "$now" >> "$STATE_FILE"

  local ctx
  ctx="state=$(rpc_result core.playback.get_state) track=$(current_track)"

  case "$strike" in
    1)
      log "event=error strike=1/$MAX_FIXES action=stop-play $ctx"
      sleep 2
      rpc core.playback.stop >/dev/null
      sleep 1
      rpc core.playback.play >/dev/null
      ;;
    2)
      log "event=error strike=2/$MAX_FIXES action=bt-reconnect+play $ctx"
      rpc core.playback.stop >/dev/null
      bt_reconnect
      rpc core.playback.play >/dev/null
      ;;
    3)
      log "event=error strike=3/$MAX_FIXES action=bt-reconnect+restart-mopidy $ctx"
      rpc core.playback.stop >/dev/null
      bt_reconnect
      systemctl restart mopidy
      # Resume if Mopidy kept the queue; a no-op on an empty tracklist
      sleep 15
      rpc core.playback.play >/dev/null
      ;;
    *)
      log "event=give-up strike=$strike/$MAX_FIXES window=${WINDOW_SECONDS}s $ctx — persistent fault, see rpi-music-server.md 'Debugging runbook'"
      return
      ;;
  esac

  date +%s > "$LAST_FIX_FILE"
  check_result "$strike/$MAX_FIXES" &
}

journalctl -fu mopidy -o cat --since now | while IFS= read -r line; do
  case "$line" in
    *"GStreamer error"*) handle_error ;;
  esac
done
