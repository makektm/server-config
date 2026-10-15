# server-config

Config and docs for a Raspberry Pi Zero 2 W music server: `pi@192.168.1.186`, hostname `music-server`. SSH is key-based and `sudo` is passwordless. `rpi-print-server.md` is history only: printing moved to another device on 2026-10-15.

## Music server problems

When music is laggy, stuttering, silent or failing to play, or Spotify or Bandcamp misbehaves, follow **"Debugging runbook (start here)"** in `rpi-music-server.md`. Work through it in order. Each script's `next:` lines point back to its steps.

- **Start with evidence from the scripts:** `music-server/healthcheck.sh` for now, `--history HOURS` for earlier. Only then read raw journals.
- **Treat the repo as the source of truth.** Before and after changing anything on the Pi, run `music-server/check-drift.sh`. Every change you make on the Pi ends up committed here, or `setup.sh` will undo it.
- **Ask the user before interrupting music.** Restarting `mopidy`, `bluealsa` or `bt-auto-connect`, reconnecting the speaker, or rebooting all cut audio. Check `core.playback.get_state` first, and ask if it's `playing`.
- **Test fixes in the watchdog offline first:** source its functions with `rpc`, `bluetoothctl`, `systemctl` and `logger` stubbed. Then deploy (runbook step 6).
