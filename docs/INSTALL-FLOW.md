🇬🇧 **English** | 🇮🇹 [Italiano](INSTALL-FLOW.it.md)

# Installation Flow

What happens between "flash the SD card" and "the appliance is running" — at a level useful for technical users, not exhaustive internals. For the beginner walk-through see [INSTALL.md](INSTALL.md); for operational customisation see [ADVANCED.md](ADVANCED.md); for architecture (services, ports, security model) see [USAGE.md](USAGE.md).

## TL;DR

`prepare-sd.sh` on your laptop → cloud-init runs `firstboot.sh` on the Pi → `firstboot.sh` calls `deploy.sh` (server) and/or `setup.sh` (client) → reboot into overlayroot + systemd-owned runtime.

## Logical flow

```text
HOST (Mac / Linux / Windows)
└─ prepare-sd.sh                      ┐ Stage repo onto SD card
   ├─ install menu (client/server/both) │ + write install.conf
   ├─ stage scripts/common modules    │ + patch user-data runcmd
   └─ patch /boot/firmware/user-data  │
                                      ┘
                          ─── flash + insert SD → power on ───

PI (boot 1 — cloud-init runs the staged hook)
└─ firstboot.sh (root)
   ├─ wait-network                            (WiFi DFS regdom fix)
   ├─ install-deps + Docker when profile needs it
   │   (Docker CE: docker-ce, docker-ce-cli, containerd.io,
   │   docker-compose-plugin — SKIPPED on the client-native /
   │   Pi Zero 2 W path, which runs snapclient as a systemd unit
   │   directly)
   ├─ install-profile resolve                 (server / client / both)
   ├─ run deploy.sh   (server stack)          ┐ runs only the path
   ├─ run setup.sh    (client stack)          │ relevant to the
   ├─ run setup-zero2w.sh (native client)     ┘ install mode
   ├─ readonly/finalize phase                 ┐ ENABLE_READONLY=true:
   │   ├─ install_initramfs_lzma_hook         │  every profile, in
   │   ├─ refresh_overlayroot_modules_dep     │  firstboot finalize,
   │   └─ raspi-config nonint do_overlayfs 0  │  only after verify
   │                                          ┘  passed
   ├─ /boot/firmware backup writers wired
   ├─ /var/lib/snapmulti-installer/.auto-installed marker
   └─ reboot

PI (boot 2 — systemd owns the runtime)
├─ overlayroot=tmpfs:recurse=0
├─ snapmulti-server.service     (server / both)
├─ snapclient.service           (client / both / native client)
├─ snapmulti-status.timer       (refresh /status page snapshot)
├─ snapmulti-state-backup.{path,timer}  (persist server.json + myMPD workdir)
└─ snapmulti-auto-boot-smoke.service    (acoustic post-reboot health cue —
                                          pass/warn/fail/skip; opt-out with
                                          SNAPMULTI_BOOT_SMOKE_TONES=off)
```

## Per-mode differences

The four install modes share the same `firstboot.sh` framework; what differs is which deploy step runs and which containers / services land on the device.

| Mode | When | What runs on first boot | Final stack |
|------|------|--------------------------|-------------|
| **server** | Pi 3 / 4 / 5 wired or WiFi, no local speakers | `deploy.sh` (server-only) | 7 server containers (snapserver, mpd, mympd, metadata, shairport-sync, librespot, tidal-connect on ARM) |
| **client** | Pi 3 / 4 / 5 with attached speaker / DAC, server elsewhere on LAN | `setup.sh` (Docker stack) | 1–3 client containers: `snapclient` always; `audio-visualizer` + `fb-display` only when `/dev/fb0` is present (headless installs skip the `framebuffer` profile) |
| **both** | Single Pi 4 / 5 acting as server + local speaker | `deploy.sh` then `setup.sh` | 7 server + 1–3 client containers on the same host (server host networking + client bridge networking; client count depends on display detection) |
| **client-native** | Pi Zero 2 W (insufficient resources for Docker) | `setup-zero2w.sh` — direct apt install of snapclient + systemd unit | 1 native service (`snapclient.service`) — no Docker |

`install-profile.sh` resolves the mode from `install.conf` (written by `prepare-sd.sh`) and from `is_pi_zero_2w` device detection. The `client-native` promotion happens transparently: an operator who chose `client` for a Pi Zero 2 W gets the native path because `client/Docker` would exceed the 512 MB RAM budget.

## Phase reference

### 1. Host: `prepare-sd.sh` / `prepare-sd.ps1`

- Shows the 3-option menu (Audio Player / Music Server / Server + Player) and the music-source menu when relevant.
- Stages the snapMULTI tree to the SD boot partition, then strips host-side junk (`__pycache__`, `._*`, `.DS_Store`).
- Writes `install.conf` with the chosen mode, music source, audio HAT.
- Bakes `server/.version` + `client/VERSION` from `git describe --tags` so the device knows which release it was flashed from.
- Patches cloud-init `user-data runcmd` so the Pi runs `/boot/firmware/snapmulti/firstboot.sh` on first boot. The new entry copies the indentation of the existing runcmd items (Imager writes them at column 0). The patch is applied to a temp copy, validated (one `runcmd:` key, hook present, a single item indent, full YAML parse when Python + PyYAML are available) and only then replaces `user-data`; no backup copy is left on the card, since `user-data` holds the password hash and WiFi key. A card that is already patched is still validated.
- Legacy Imager cards with `firstrun.sh` get a hook that probes `/boot/firmware/snapmulti/firstboot.sh` first, then `/boot/snapmulti/firstboot.sh`.
- Adds `systemd.mask=` tokens to `cmdline.txt` for the Pi OS swap / zram units and `NetworkManager-wait-online.service`.
- Enables the memory cgroup in `cmdline.txt` (`cgroup_enable=memory cgroup_memory=1`, drops `cgroup_disable=memory`), so the containers firstboot creates get their memory limits. `deploy.sh` / `setup.sh` stop with "reboot, then run again" when the running kernel lacks it.
- PowerShell sibling (`prepare-sd.ps1`) does the same for Windows (Windows PowerShell 5.1: the script is kept pure ASCII). It also rewrites every staged text file and `install.conf` with LF line endings and no BOM; the repo's `.gitattributes` pins LF for everything that runs on the Pi.

### 2. Pi: cloud-init → `firstboot.sh`

- cloud-init's `runcmd` executes `/boot/firmware/snapmulti/firstboot.sh` as root.
- Progress is rendered to `/dev/tty1` (HDMI console) via `scripts/common/progress.sh` — full-screen TUI, ASCII-only, no-op when SSH-launched.
- Resilient against partial failures: every phase writes a checkpoint marker (`.done-<phase>`) in `/var/lib/snapmulti-installer/` so a re-run resumes instead of restarting from zero. Nothing re-runs `firstboot.sh` automatically — cloud-init `runcmd` runs once per instance — so recovery is a manual `sudo bash /boot/firmware/snapmulti/firstboot.sh` (it clears `.install-failed` itself) or a reflash. Successful completion flips `/var/lib/snapmulti-installer/.auto-installed`; a partial failure flips `.install-failed` instead — both in the same directory, NOT on the boot partition.
- The failure trap is installed before `install.conf` is parsed, so even the earliest aborts (missing `/boot/firmware/snapmulti`, malformed `install.conf`, Pi Zero 2 W server guard) write `.install-failed`, a diagnostic bundle and a console message naming the recovery. It also plays the descending **fail** tone through `play-smoke-tone.sh` when an ALSA card is present (best-effort, honours `TEST_TONE=false`), so headless installs fail audibly.
- Docker CE apt steps wait for the dpkg lock and retry up to 3 times; the apt output goes to the install log.

### 3. Pi: server path — `deploy.sh`

Server-only / both mode. Steps:

- Hardware detection → resource profile (minimal / standard / performance) writes `*_MEM_LIMIT` env vars to `.env`.
- Directory layout under `/opt/snapmulti/`.
- `docker compose pull` + `up -d` for 7 server services.
- Validates `verify_services` (containers healthy in `MPD_START_PERIOD + 120s` grace window).

### 4. Pi: client path — `setup.sh`

Client / both mode (Pi 3 / 4 / 5). Steps:

- Audio HAT detection (EEPROM → I²C scan → USB fallback).
- ALSA `/etc/asound.conf` written from the detected HAT.
- **HAT confirmation tone** — immediately after detection, `setup.sh` plays a single 1-second 440 Hz tone (the "A" note) through the just-configured ALSA output. This is the first audible cue the operator hears: it confirms in one stroke that the DAC was detected, ALSA is wired, and the amplifier is on with reasonable volume. Suppress with `TEST_TONE=false` in `install.conf` before flashing.
- mDNS server discovery (or `SNAPSERVER_HOST` override).
- Read-only prep: with `ENABLE_READONLY=true` it installs `fuse-overlayfs` and switches Docker to it before the image pull. Under firstboot (`--auto`, `SNAPMULTI_DEFER_OVERLAYROOT=1`) it stops there: overlayroot is armed by firstboot's finalize (phase 6) after the client verify, so a failed pull / verify leaves a writable root and a writable `/boot/firmware`. A standalone `setup.sh` run still arms overlayroot itself.
- During firstboot, `docker compose up -d` starts ONLY `snapclient` with `COMPOSE_PROFILES=""`. The `framebuffer` profile (audio-visualizer + fb-display) is deferred to the post-reboot `snapclient.service`, so the install TUI on `/dev/tty3` is not stomped by fb-display drawing on `/dev/fb0`. After the reboot, `snapclient.service` reads `.env` with `COMPOSE_PROFILES=framebuffer` and the full client stack comes up.
- Tidal satellite (client mode, `TIDAL_SATELLITE_SERVER` set in `install.conf`): after the client verify, firstboot moves the staged `tidal-satellite/` tree to `/opt/tidal-satellite`, writes its `.env` (server, the client's `IMAGE_TAG`, time zone), pulls and starts `tidal-relay` + `tidal-connect`, and requires both healthy before finalize. A non-empty `TIDAL_SATELLITE_SERVER` on any other profile (including client-native) stops the install at the start. Empty: the staged tree is removed. See [ADVANCED.md](ADVANCED.md#tidal-on-a-non-arm-server).

### 5. Pi: native-client path — `setup-zero2w.sh`

Pi Zero 2 W only (RAM budget excludes Docker). Steps:

- Direct `apt install snapclient`.
- Generates a `snapclient.service` systemd unit with `ExecStartPre` for mDNS server discovery + IPv4 host pinning.
- WiFi watchdog + DSCP marking applied via boot-tune.sh (server profile-style, scaled down).

### 6. Pi: overlayroot + final reboot

Runs in `firstboot.sh`'s finalize step (`setup_readonly_fs`) for every profile when `ENABLE_READONLY=true`, after all deploy / setup verification has passed.

- `install_initramfs_lzma_hook` ships `/etc/initramfs-tools/hooks/snapmulti-lzma` so kmod inside initramfs can decompress `overlay.ko.xz`.
- `refresh_overlayroot_modules_dep` runs `depmod -a` per kernel under `/lib/modules/*` (catches the post-`apt full-upgrade` next-boot kernel whose modules.dep would otherwise be stale).
- `raspi-config nonint do_overlayfs 0` writes the cmdline.txt token + `/etc/overlayroot.local.conf`.
- `persist_overlayroot_enabled` confirms persistence.
- `firstboot.sh` reboots. Next boot mounts `/` as overlay tmpfs (`tmpfs:recurse=0` — overlay only `/`, leave NFS/USB writable), and systemd owns the runtime from then on.

## Failure modes & recovery

`firstboot.sh` writes `/var/lib/snapmulti-installer/.install-failed` if any phase aborts (NOT on the boot partition — `/boot/firmware/` holds diagnostic + backup artefacts, not the marker). What boots afterwards depends on **where** in the pipeline it aborted: a failure BEFORE `deploy.sh` / `setup.sh` (e.g. wait-network, install-deps, Docker install) leaves a device with no snapMULTI services installed and overlayroot off — the device is reachable via SSH but does nothing. A late-phase failure AFTER `deploy.sh` has wired the server stack (e.g. `verify_services` timeout, finalize abort) leaves `snapmulti-server.service` already installed: systemd's `Restart=on-failure` then brings the containers up autonomously after the install gave up, masking the missing finalize — a device that looks healthy on the LAN but actually has overlayroot OFF. The two common late-phase causes:

- **Large NFS / SMB library exceeds `verify_services` healthcheck window** — `deploy.sh` derives `MPD_START_PERIOD` from `MUSIC_SOURCE` (300 s for `nfs`/`smb`/`network`, 30 s otherwise) and writes it to `.env`, ignoring any value pre-set in `install.conf`. Recovery is a 3-step procedure: (1) edit `/opt/snapmulti/.env` directly to raise the value (`sudo sed -i 's/^MPD_START_PERIOD=.*/MPD_START_PERIOD=3600s/' /opt/snapmulti/.env`); (2) clear the failure marker (`sudo rm /var/lib/snapmulti-installer/.install-failed`); (3) rerun the installer from the copy on the boot partition (`sudo bash /boot/firmware/snapmulti/firstboot.sh`). `firstboot.sh` is idempotent — it skips steps the prior run completed and resumes from the failure point. See [TROUBLESHOOTING.md — Install marked failed but containers run](TROUBLESHOOTING.md#install-marked-failed-but-containers-run) for the full recovery procedure.
- **Docker Hub rate limit** — `docker login` on the Pi, then re-run `sudo bash /boot/firmware/snapmulti/firstboot.sh`.

`/status` HTTP page on the server (`http://<server>.local:8083/status`) and the diagnostic bundle (`/usr/local/bin/save-diagnostics`) are the operator's two debugging surfaces. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) for the full failure-mode table.

## See also

- [INSTALL.md](INSTALL.md) — beginner install walk-through.
- [ADVANCED.md](ADVANCED.md) — multi-room, NFS/SMB library, custom `.env`, manual deploy, read-only filesystem, update strategy.
- [USAGE.md](USAGE.md) — architecture reference (services, ports, security, mDNS).
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — failure modes + diagnostic bundle recovery.
- [HARDWARE.md](HARDWARE.md) — supported boards + HATs.
