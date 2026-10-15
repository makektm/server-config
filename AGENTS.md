# server-config

Config and docs for two Raspberry Pi Zero 2 W servers. The music and print servers run on the same Pi: `pi@192.168.1.186`, hostname `printer`. SSH is key-based and `sudo` is passwordless.

## Music server problems

When music is laggy, stuttering, silent or failing to play, or Spotify or Bandcamp misbehaves, follow **"Debugging runbook (start here)"** in `rpi-music-server.md`. Work through it in order. Each script's `next:` lines point back to its steps.

- **Start with evidence from the scripts:** `music-server/healthcheck.sh` for now, `--history HOURS` for earlier. Only then read raw journals.
- **Treat the repo as the source of truth.** Before and after changing anything on the Pi, run `music-server/check-drift.sh`. Every change you make on the Pi ends up committed here, or `setup.sh` will undo it.
- **Ask the user before interrupting music.** Restarting `mopidy`, `bluealsa` or `bt-auto-connect`, reconnecting the speaker, or rebooting all cut audio. A reboot also stops printing. Check `core.playback.get_state` first, and ask if it's `playing`.
- **Test fixes in the watchdog offline first:** source its functions with `rpc`, `bluetoothctl`, `systemctl` and `logger` stubbed. Then deploy (runbook step 6).
