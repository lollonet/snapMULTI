🇬🇧 **English** | 🇮🇹 [Italiano](USAGE.it.md)

# Architecture Reference

The "how it's put together" reference — services, ports, audio sources, security model, mDNS, systemd units. This file is **not a how-to**. For operational procedures (multi-room, NFS, custom `.env`, manual deploy, MPD CLI, JSON-RPC) see [ADVANCED.md](ADVANCED.md). For first-time install see [INSTALL.md](INSTALL.md). For the technical pipeline behind the install (host `prepare-sd.sh` → cloud-init → `firstboot.sh` → reboot) see [INSTALL-FLOW.md](INSTALL-FLOW.md). For failures see [TROUBLESHOOTING.md](TROUBLESHOOTING.md). For hardware compatibility see [HARDWARE.md](HARDWARE.md).

## Architecture

> Architectural rationales are recorded in [`docs/adr/`](adr/ADR-INDEX.md). The most relevant for this section: [ADR-001](adr/ADR-001.host-networking.md) (host networking — why every container uses `network_mode: host`) and [ADR-002](adr/ADR-002.fifo-audio-routing.md) (named pipes in `/audio/` for source → snapserver routing).

Server stack (7 containers, host networking):

| Container | Role | Port |
|-----------|------|------|
| `snapserver` | Audio streaming + JSON-RPC control (also runs `meta_shairport.py`, the AirPlay cover-art server) | 1704, 1705, 1780, 4953, 5858 |
| `mpd` | Music library playback (FIFO out) | 6600, 8000 |
| `mympd` | Web UI for MPD | 8180 |
| `shairport-sync` | AirPlay receiver (FIFO out) | 5000 |
| `librespot` | Spotify Connect (FIFO out) | 24879 (localhost only) + ephemeral |
| `tidal-connect` | Tidal Connect, ARM only (FIFO out) | 2019 |
| `tidal-relay` | Optional (`tidal-relay` profile): Tidal from a Pi satellite for non-ARM servers — see [ADVANCED.md](ADVANCED.md#tidal-on-a-non-arm-server) | 4954, 4955 |
| `metadata` | Cover art + track info | 8082 (WS), 8083 (HTTP) — see [CLIENT-METADATA.md](CLIENT-METADATA.md) for integration patterns |

At startup, myMPD adds shortcuts to albums, playlists, favorite radio stations and the playback queue if the Home screen is empty.

Audio chain: source → FIFO pipe in `/audio/` → snapserver → FLAC over network → snapclient → ALSA out. Unified format `44100:16:2` (44.1 kHz / 16-bit / stereo) across all sources, no resampling.

Client stack (3 containers on Pi 3/4/5; native snapclient `.deb` on Pi Zero 2W):
`snapclient` + `audio-visualizer` (port 8081, bound to `127.0.0.1`) + `fb-display` (HDMI cover art).

### Ports

All server containers use host networking, so these are ports on the server's own IP. An Audio Player opens no LAN ports of its own (its visualizer WebSocket listens on `127.0.0.1:8081` only).

| Port | Protocol | Direction | Service | Purpose |
|------|----------|-----------|---------|---------|
| 1704 | TCP | Server → Clients | snapserver | Audio streaming |
| 1705 | TCP | Bidirectional | snapserver | Snapcast JSON-RPC control |
| 1780 | HTTP | Bidirectional | snapserver | Snapweb UI + HTTP API |
| 4953 | TCP | Inbound | snapserver | TCP audio input (ffmpeg / Android streaming) |
| 5858 | HTTP | Inbound | snapserver (`meta_shairport.py`) | AirPlay cover art |
| 5000 | TCP | Inbound | shairport-sync | AirPlay (RTSP) |
| 2019 | TCP | Inbound | tidal-connect | Tidal Connect discovery (ARM only) |
| 4954 | TCP | Inbound | tidal-relay | Tidal satellite PCM (`tidal-relay` profile only) |
| 4955 | TCP | Inbound | tidal-relay | Tidal satellite metadata (`tidal-relay` profile only) |
| 24879 | WebSocket | Localhost only | librespot | go-librespot API for Spotify metadata / control |
| ephemeral | TCP | Inbound | librespot | Spotify Connect zeroconf (random port) |
| 6600 | TCP | Bidirectional | mpd | MPD protocol (client control) |
| 8000 | HTTP | Server → Clients | mpd | MPD HTTP audio stream |
| 8180 | HTTP | Bidirectional | mympd | myMPD web UI |
| 8082 | WebSocket | Server → Clients | metadata | Track info push |
| 8083 | HTTP | Server → Clients | metadata | Landing page, `/status`, cover art, health |
| 5353 | UDP | Multicast | host `avahi-daemon` | mDNS autodiscovery |

Firewall rules for these ports: [ADVANCED.md — Firewall rules](ADVANCED.md#firewall-rules).

### Port conflicts

Because of host networking, a port already held by another program on the server makes the matching container crash at start. `deploy.sh` checks 1704, 1705, 1780, 2019, 4953, 5000, 5858, 6600, 8000, 8082, 8083, 8180 and 24879 before starting the stack and prints `Port <N> already in use by <process>` for each conflict. Typical culprits on a reused host: a system MPD (6600, 8000), another Snapcast server (1704/1705/1780), another AirPlay receiver (5000). Find the holder with `sudo ss -tlnp | grep ':<N> '`, stop or disable that program (`sudo systemctl disable --now <service>`), then `sudo systemctl restart snapmulti-server.service`.

## Container security model

Defaults applied to every container in `docker-compose.yml`:

| Setting | Value | Why |
|---------|-------|-----|
| `cap_drop` | `ALL` | Containers don't need root capabilities for audio routing |
| `read_only` | `true` + tmpfs at `/tmp` / `/run` | Compromised process can't write to image or persist code |
| `no-new-privileges` | `true` | Setuid binaries inside the container can't escalate |
| `user` | `PUID:PGID` (default `1000:1000`) | Non-root process inside the container |
| Resource limits | mem + CPU per service in `deploy.resources` | One runaway container can't starve the rest |

**Exception 1 — D-Bus / Avahi containers** (`snapserver`, `shairport-sync`, `librespot`): need `apparmor:unconfined` to access the host's D-Bus socket for mDNS advertisement (Avahi) and `cap_add: DAC_OVERRIDE` to write to the named-pipe FIFOs owned by the host's `PUID` user. AppArmor in the default Ubuntu profile blocks the D-Bus connection otherwise. `mpd` also mounts the D-Bus socket for its own mDNS announcement and runs `apparmor:unconfined` too, without `DAC_OVERRIDE`. Raspberry Pi OS does not enforce AppArmor, so the setting matters on AppArmor hosts (Ubuntu, Debian with AppArmor). `tidal-connect` keeps the default profile: it runs as root and only on ARM, where the supported OS does not enforce AppArmor. Everything else stays dropped.

**Exception 2 — `tidal-connect`** (ARM only): runs as root because the proprietary upstream binary needs it. **Enabled by default on ARM installs** — `deploy.sh` writes `COMPOSE_PROFILES=tidal` into `/opt/snapmulti/.env` so the `tidal` profile is active out of the box on Pi 3/4/5. To **opt out** (e.g. for a fully free-software stack), see [ADVANCED.md — Disabling Tidal Connect](ADVANCED.md#disabling-tidal-connect). See [Tidal Connect security note](#tidal-connect-security-note) for the full disclosure.

**Privacy / telemetry**: There is no snapMULTI cloud service, hosted control plane, telemetry endpoint, analytics SDK, or snapMULTI account. Runtime control and metadata APIs are local LAN services. External network traffic still exists for normal dependencies and chosen integrations: OS/Docker downloads during install/update, Docker Hub image pulls, Spotify/Tidal/AirPlay provider traffic, and metadata/artwork lookups.

**Update check**: besides the integrations above, snapMULTI makes one request of its own — a release check. The `metadata` service fetches `https://api.github.com/repos/lollonet/snapMULTI/releases/latest` at most once every 24 hours (and again after the container restarts) so that `/status` and `/version` can show `Update available`. It is a plain unauthenticated HTTPS `GET` with aiohttp's default `User-Agent` (`Python/<version> aiohttp/<version>`) and no other identifying headers — no device ID, hostname, or usage data is sent — but GitHub sees your public IP address. There is no setting to turn it off; block `api.github.com` on your router if you need to.

**Threat model**: snapMULTI is designed for a trusted LAN — server and clients on the same subnet behind a residential router. Out-of-scope: WAN exposure (no authentication on JSON-RPC, Snapweb or myMPD), multi-tenant scenarios, malicious clients on the LAN. If you need any of those, put a reverse proxy with auth in front and set `bind_to_address = 127.0.0.1` in the relevant sections of `config/snapserver.conf`.

## Audio Sources

9 sources defined in `config/snapserver.conf` (5 active, 4 available as commented examples):

| # | Stream ID | Type | How to play |
|---|-----------|------|-------------|
| 1 | `MPD` | pipe | myMPD web UI at `:8180`, or any MPD client (`mpc`, Cantata, MPDroid) on port `6600` |
| 2 | `Tidal` | pipe (ARM only) | Cast from the Tidal app — appears as `<hostname> Tidal` |
| 3 | `AirPlay` | pipe | Cast from iOS / macOS — appears as `<hostname> AirPlay` |
| 4 | `Spotify` | pipe | Cast from any Spotify Premium app — appears as `<hostname> Spotify` |
| 5 | `TCP-Input` | tcp (server, :4953) | Stream raw PCM from anywhere: `ffmpeg ... tcp://<server>:4953` |
| 6 | `LineIn` | alsa | Capture from ALSA device. Uncomment in `snapserver.conf` |
| 7 | `AutoSwitch` | meta | Auto-failover across other streams. Uncomment in `snapserver.conf` |
| 8 | `Alert` | file | Play a fixed audio file on demand. Uncomment in `snapserver.conf` |
| 9 | `Remote` | tcp (client) | Pull from another TCP server. Uncomment in `snapserver.conf` |

Source-specific params (FIFO path, controlscript, sample format) live inline in `config/snapserver.conf` — that file is the authoritative reference.

### Source support tiers

snapMULTI does not promise the same level of long-term support for every source. Read this before you build a workflow that depends on one.

| Source | Tier | Note |
|--------|------|------|
| Snapcast, MPD, AirPlay (shairport-sync), TCP-Input | First-class | Open-source dependencies, snapMULTI's long-term commitment to keep working |
| Spotify Connect | Best-effort | Requires Premium. Depends on reverse-engineered `go-librespot` upstream; historical crashes tracked per release |
| Tidal Connect | Best-effort, sunset expected | Proprietary `ifi-companion` binary on EOL Raspbian Stretch base image. Bookworm migration verified infeasible (2026-05-06). Will be removed when the upstream container breaks. **Do not build workflows that depend on Tidal long-term.** |

### Customising device names

AirPlay, Spotify and Tidal default to `<hostname> AirPlay` / `<hostname> Spotify` / `<hostname> Tidal`. Override via `AIRPLAY_NAME` / `SPOTIFY_NAME` / `TIDAL_NAME` in `.env` — see [ADVANCED.md — Custom config](ADVANCED.md#custom-config--env-files).

### Tidal Connect security note

<a id="tidal-connect-security-note"></a>
Tidal Connect is **enabled by default on ARM installs** (`deploy.sh` writes `COMPOSE_PROFILES=tidal` to `/opt/snapmulti/.env` on Pi 3/4/5). To opt out for a fully free-software stack, see [ADVANCED.md — Disabling Tidal Connect](ADVANCED.md#disabling-tidal-connect). The upstream container is built on Raspbian Stretch (EOL 2019), pulls packages from `archive.debian.org` with `trusted=yes`, and contains a proprietary unmaintained binary. ARM only (no x86_64 build exists). Read the disclosure block in `docker-compose.yml` before keeping it enabled.

### Streaming from Android (no native cast)

| Method | App | Quality | Setup |
|--------|-----|---------|-------|
| AirPlay sender | AirMusic, AllStream | Good | Install app → select AirPlay target `<hostname> AirPlay` |
| TCP via BubbleUPnP | BubbleUPnP + ffmpeg relay | Good | Capture in BubbleUPnP, relay `ffmpeg ... tcp://server:4953` |
| Direct TCP | Termux + ffmpeg | Lossless | `ffmpeg -f pulse -i default -f s16le -ar 44100 -ac 2 tcp://server:4953` |

## Control Interfaces

| Interface | URL | What it does |
|-----------|-----|--------------|
| **Snapweb** | `http://<server>:1780` | Switch sources per speaker, group/ungroup, per-room volume |
| **myMPD** | `http://<server>:8180` | Browse music library, queues, playlists, cover art |
| **System status** | `http://<server>:8083/status` | Container + audio + NFS health, plus a system-vitals badge (SoC temperature · CPU load · 24 h audio-resync count) — auto-refresh |
| **Snapcast Android app** | [Play Store](https://play.google.com/store/apps/details?id=de.badaix.snapcast) | Mobile equivalent of Snapweb |

Quick rules:
- Play music from library → myMPD
- Switch a speaker's source → Snapweb or the Android app
- Cast from Spotify/AirPlay/Tidal → the source app picks the speaker
- Health check → `/status` page

Power-user commands (MPD CLI, JSON-RPC source switching, custom `.env`): [ADVANCED.md](ADVANCED.md).

## Autodiscovery (mDNS)

Snapcast, AirPlay, Spotify and Tidal advertise themselves on the LAN via the **host's** `avahi-daemon` (D-Bus socket bind-mounted into the relevant containers). Required at the host: `systemctl is-active avahi-daemon` returns `active`. **Do not run avahi-daemon inside containers** — port 5353 conflicts with the host.

On server and both installs the host also publishes the landing page (metadata-service HTTP, port 8083, `/` redirects to `/status`) as `_http._tcp` **"snapMULTI on &lt;hostname&gt;"**, from a static Avahi service file `/etc/avahi/services/snapmulti-http.service` written by `deploy.sh` (client-only installs don't get it). The same URL is shown on the HDMI console login screen via `/etc/issue.d/snapmulti.issue` (`http://<hostname>.local:8083/` and the IPv4 form).

Snapcast 0.35.x quits its Avahi poll loop on `AVAHI_CLIENT_FAILURE` with no retry. As of v0.7.5 the systemd units no longer use `PartOf=avahi-daemon.service` — that cascade was too aggressive (any host avahi restart tore down the whole Compose stack). Recovery is now explicit and operator-initiated: `scripts/common/system-tune.sh::tune_avahi_daemon` restarts `avahi-daemon` and then explicitly restarts `snapmulti-server.service` + `snapclient.service` so the libavahi-client connections inside snapcast are re-established. Routine `ExecStop` is `docker compose stop -t 5` (non-destructive), so a clean start cycle is 2–5 s instead of the 30–40 s teardown of the previous `compose down` model.

Quick verify:

```bash
avahi-browse -r _snapcast._tcp --terminate
avahi-browse -r _raop._tcp --terminate
avahi-browse -r _http._tcp --terminate   # "snapMULTI on <hostname>" (server)
ss -tlnp | grep -E '1704|1705|1780'
```

When discovery fails, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — the relevant sections are "Device doesn't show up on the network / `.local` doesn't resolve" (your Pi is invisible to clients), "Speakers don't find the server (snapclient won't connect)" (snapclient discovery), and "Spotify / AirPlay / Tidal not visible in the casting app" (source-app discovery).

## Systemd Units

systemd owns container lifecycle after install (ADR-005). Docker `restart: unless-stopped` handles crashes, systemd handles boot.

- Server: `snapmulti-server.service` (with `ExecStartPre=restore-snapmulti-state` for snapcast group + myMPD state + MPD database restore from `/boot/firmware/snapmulti-backup/` — see [ADVANCED.md](ADVANCED.md#read-only-filesystem)), `snapmulti-status.timer`, `snapmulti-backup.timer` (MPD database backup), `snapmulti-state-backup.path` (event-driven on myMPD state changes — the script snapshots the whole workdir), `snapmulti-state-backup.timer` (5-min safety net — captures snapserver `server.json` periodically; the `lastSeen` heartbeats every ~3 s rule out an event-driven trigger on that file)
- Client: `snapclient.service`, `snapclient-discover.timer`, `snapclient-display.service` (HDMI clients only)
- All: `snapmulti-boot-tune.service`, `snapmulti-avahi-name.timer` (takes the Avahi host name back after a `<hostname>-2` conflict rename, 3 min after boot then every 15 min), `snapmulti-auto-boot-smoke.service` (acoustic post-boot health cue — see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#health-check-tones) for cue vocabulary and opt-out)

Inspect with `systemctl cat <unit>`. Deployment paths and update strategy: [ADVANCED.md](ADVANCED.md#deployment-without-prepare-sd).

## Logs & Diagnostics

Log-viewing and container-health commands live in [TROUBLESHOOTING.md — Logs that matter](TROUBLESHOOTING.md#logs-that-matter). Install-time and post-install failures, plus the diagnostic-bundle workflow: [TROUBLESHOOTING.md](TROUBLESHOOTING.md).
