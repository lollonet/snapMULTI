# snapMULTI — Project Instructions

## Documentation SSOT (Single Source of Truth)

Each topic has ONE authoritative document. Other files link to it — never duplicate content.
Italian translations (`*.it.md`) mirror the English docs and must stay in sync.

| Topic | Owner |
|-------|-------|
| Architecture, services, ports, audio sources, security model, mDNS overview, systemd units | `docs/USAGE.md` |
| Source config + parameter reference (inline comments) | `config/snapserver.conf` |
| Hardware, network, recommended setups | `docs/HARDWARE.md` |
| First-time install — flash → boot → listen, basic path only | `docs/INSTALL.md` |
| Install pipeline overview (host → cloud-init → firstboot → reboot) — for technical users / contributors | `docs/INSTALL-FLOW.md` |
| Multi-room, NFS/SMB library, custom `.env`, manual deploy, read-only fs, MPD CLI, JSON-RPC, update strategy | `docs/ADVANCED.md` |
| First-boot failures, mDNS troubleshooting, audio issues, container restart loops, diagnostic bundle recovery | `docs/TROUBLESHOOTING.md` |
| Value prop + quick start | `README.md` |
| Changelog | `CHANGELOG.md` |
| Quality gates (tools, paths, thresholds) | `CONTROL.yaml` |
| Client integration patterns (UI / displays / external controllers consuming metadata) | `docs/CLIENT-METADATA.md` |

**Rules:**
- README is an appliance manual — what it does, how to install, how to connect. No jargon. The "Quick start" section in README covers the 4-step onramp; the detailed walk-through lives in `docs/INSTALL.md`.
- New source type → update `config/snapserver.conf` + `docs/USAGE.md` "Audio Sources" table + `README.md` source table
- Source parameter changes → `config/snapserver.conf` only (it is the schema reference)
- Services/ports/security-model/architecture changes → `docs/USAGE.md` only
- Hardware/network changes → `docs/HARDWARE.md` only
- Install procedure (basic path) changes → `docs/INSTALL.md` only
- Internal install-pipeline changes (firstboot phase order, marker paths, deploy/setup wiring) → `docs/INSTALL-FLOW.md` only
- Operations / customisation / power-user how-tos → `docs/ADVANCED.md` only
- Failure-mode tables, recovery procedures → `docs/TROUBLESHOOTING.md` only
- README links to docs/ for anything technical — never inline technical details
- Quality gate changes → update `CONTROL.yaml` + CI workflow + pre-push hook + `scripts/ci/gate.sh` together (see "Quality gate")
- Linter versions (shellcheck, hadolint, ruff) and the Python version are pinned only in `.github/workflows/validate.yml`; `scripts/ci/gate.sh` reads all four and `scripts/git-hooks/pre-push` reads the three linter pins (it does not check the Python version) — bump the pin in validate.yml, never in the scripts

## Deployment Targets

| Audience | Hardware | Method | Scripts |
|----------|----------|--------|---------|
| **Beginners** | Raspberry Pi 4 | Zero-touch SD | `prepare-sd.sh` → `firstboot.sh` → `deploy.sh`/`setup.sh` |
| **Advanced** | Pi4 or x86_64 | Automated or Manual | `deploy.sh` (optional) |

**Beginners**: No Linux administration required. Flash SD card on another computer, run `prepare-sd.sh` (or `prepare-sd.ps1` on Windows), choose what to install, insert in Pi, power on. HDMI shows a TUI progress display during installation (~15-20 min on Pi 4/5; longer on Pi 3 / Pi Zero 2 W). The Pi becomes a dedicated audio appliance.

**Advanced**: Clone repo on any Linux host (Pi, x86_64, VM, NAS). Use `deploy.sh` for automation (hardware detection, directory setup, resource profiles) or skip it and just run `docker compose up`.

### Unified Installer

snapMULTI is a monorepo. The client (formerly `snapclient-pi`) lives at `client/`.

`prepare-sd.sh` presents a 3-option menu:
1. **Audio Player** (client) — snapclient + optional cover art display
2. **Music Server** (server) — Spotify, AirPlay, MPD, Tidal, Snapcast
3. **Server + Player** (both) — both on the same Pi

The choice is written to `install.conf` on the SD card. `firstboot.sh` reads it and runs the appropriate installer(s).

### First-Boot Chain

`prepare-sd.sh` → cloud-init `runcmd` → `firstboot.sh` → `deploy.sh` / `setup.sh` → reboot

1. **prepare-sd.sh** (runs on host Mac/Linux/Windows): shows install menu, copies project files to boot partition, writes `install.conf`, sets 800x600 HDMI resolution, patches cloud-init `user-data`
2. **firstboot.sh** (runs on Pi as root): reads `install.conf`, sources `common/progress.sh` for TUI display, waits for network (with WiFi regulatory domain fix for 5 GHz DFS channels), installs git + Docker, runs `deploy.sh` (server) and/or `setup.sh --auto` (client), verifies containers healthy, reboots
3. **deploy.sh** (server): hardware detection, directory setup, `.env` generation, `docker compose pull && up`
4. **setup.sh** (client): audio HAT detection, ALSA config, Docker environment, image pull

### Headless Client Detection

For client installs, `firstboot.sh` detects whether an HDMI display is connected:
- **Display attached**: Full stack — snapclient + audio-visualizer + fb-display
- **Headless**: Audio only — snapclient container (no visual components)

Detection checks `/dev/fb0` and `/sys/class/drm/card*-HDMI-*/status`.

### Both Mode (Server + Player)

When both are installed on the same Pi:
- Server: `/opt/snapmulti/` — host networking (ports 1704, 1705, 1780, 6600, 8082, 8083, 8180)
- Client: `/opt/snapclient/` — bridge networking (port 8081)
- Client auto-connects to `127.0.0.1` (local server)

### Progress Display (`scripts/common/progress.sh`)

Full-screen TUI on `/dev/tty1` (HDMI console), no-op when run via SSH.
- ASCII-safe characters only (Linux framebuffer PSF fonts lack Unicode symbols)
- Auto-detects HD screens (>1000px) and sets `Uni3-TerminusBold28x14` font
- Configurable step names and weights — caller sets `STEP_NAMES` and `STEP_WEIGHTS` arrays before sourcing
- `PROGRESS_TITLE` controls the header text (defaults to "snapMULTI Auto-Install")
- Background spinner animation with ease-out progress curve

## Project Structure

```
snapMULTI/
  client/                    # Audio player (formerly snapclient-pi repo)
  contrib/
    tidal-satellite/         # Optional: Tidal on a Pi for non-ARM servers (compose + .env.example; staged on client SDs, started when install.conf sets TIDAL_SATELLITE_SERVER)
  config/
    snapserver.conf          # Snapcast server config (5 active + 4 commented sources)
    mpd.conf                 # MPD config (FIFO + HTTP outputs)
    shairport-sync.conf      # shairport-sync pipe backend config
    tidal-asound.conf        # ALSA config for Tidal Connect FIFO output (ARM only)
    go-librespot.yml         # go-librespot config (pipe backend, WebSocket API, zeroconf)
  scripts/
    deploy.sh                # Server deployment (profiles, FIFO setup, validation)
    firstboot.sh             # Unified first-boot installer (reads install.conf)
    prepare-sd.sh            # Unified SD card prep (menu: client/server/both)
    prepare-sd.ps1           # Windows PowerShell equivalent of prepare-sd.sh
    airplay-entrypoint.sh    # AirPlay container entrypoint (DEVICE_NAME sanitization)
    common/                  # Shared shell libraries
      progress.sh            # TUI progress display for HDMI console (/dev/tty1)
      unified-log.sh         # Logging: install log + TUI feed, coloured CLI output (info, warn, error)
      sanitize.sh            # Input sanitization helpers
    tidal/                   # Tidal Connect entrypoint scripts
      entrypoint.sh          # Container entrypoint (ALSA config, speaker controller, metadata bridge)
      common.sh              # Configuration helpers (adapted from GioF71's wrapper)
      tidal-meta-bridge.sh   # Metadata scraper (tmux TUI → JSON file)
      tidal-relay.py         # Tidal satellite relay: Pi send / server receive (tidal-relay profile)
    ci/                      # Quality gate and CI guards
      gate.sh                # Single fail-fast gate (compose, shellcheck, hadolint, ruff, pytest, changelog, docs)
      check-changelog.sh     # Code change without a CHANGELOG.md entry fails
      check-docs.sh          # Links, cited repo paths, EN/IT parity (rules in check_docs.py)
  docs/
    HARDWARE.md              # Hardware & network guide
    INSTALL.md               # First-time install (basic path)
    ADVANCED.md              # Operations & customisation (multi-room, NFS, manual deploy, etc.)
    TROUBLESHOOTING.md       # Failure modes + diagnostic bundle recovery
    USAGE.md                 # Architecture reference (services, ports, security, audio sources)
    *.it.md                  # Italian translations
  .github/workflows/
    build-push.yml           # Dual-arch build + push to Docker Hub (5 images; Spotify uses upstream)
    deploy.yml               # SSH deploy (workflow_call, 7 containers)
    build-test.yml           # PR-only Docker build validation (5 Dockerfiles; Spotify uses upstream)
    validate.yml             # docker-compose syntax, shellcheck, env template
    claude-code-review.yml   # Automated PR review
    claude.yml               # Claude CI helper
  mympd/
    workdir/                 # myMPD persistent data
    cachedir/                # myMPD cache (album art, etc.)
  docker/
    metadata-service/
      metadata-service.py    # Server-side metadata + cover art service (WS:8082, HTTP:8083)
  install.conf.template      # Template for install type marker
  Dockerfile.snapserver      # Snapserver + Snapweb (from badaix/snapcast, multi-stage)
  Dockerfile.shairport-sync  # AirPlay receiver (pipe output)
  Dockerfile.mpd             # MPD + ffmpeg (Alpine)
  Dockerfile.metadata        # Metadata service (Python 3.15, aiohttp + websockets)
  Dockerfile.tidal           # Tidal Connect (extends edgecrush3r base with ALSA plugins)
  docker-compose.yml         # 7 service definitions (6 core + tidal [ARM]), host networking
  .env.example               # Environment template
```

### Spotify Connect

Uses `ghcr.io/devgianlu/go-librespot` (Go reimplementation of Spotify Connect).

- **No custom Dockerfile** — uses upstream image directly, configured via `config/go-librespot.yml`
- **Audio routing**: Spotify app → go-librespot → pipe backend → `/audio/spotify_fifo` → snapserver
- **Metadata**: WebSocket API on port 24879 → `meta_go-librespot.py` (ships with Snapcast) → JSON-RPC to snapserver
- **Playback control**: Bidirectional — play/pause/next/seek from Snapcast clients back to Spotify
- **Device naming**: Uses hostname by default (e.g., "pi-server Spotify"). Override with `SPOTIFY_NAME` env var
- **Requires**: Spotify Premium (Connect is a Premium feature)
- **Architectures**: amd64 + arm64

### Tidal Connect

ARM-only audio source using `edgecrush3r/tidal-connect` as base image (Raspbian Stretch).

- **Dockerfile.tidal**: Extends base image with `libasound2-plugins` (ALSA FIFO routing), `ca-certificates` (TLS), and `tmux` (metadata scraping) from Debian Stretch archive. Base image is EOL Raspbian Stretch — packages come from `archive.debian.org`
- **Audio routing**: Tidal app → ALSA default device → `config/tidal-asound.conf` (rate converter + FIFO plugin) → `/audio/tidal_fifo` named pipe → snapserver
- **config/tidal-asound.conf**: speex rate converter (44100 Hz) → FIFO output. Validated by `deploy.sh` on ARM systems
- **Device naming**: Uses hostname by default (e.g., "pi-server Tidal"). Override with `TIDAL_NAME` env var
- **scripts/tidal/entrypoint.sh**: Sanitizes `FRIENDLY_NAME`, starts `speaker_controller_application` in tmux (for metadata), launches `tidal-meta-bridge.sh`, configures ALSA
- **scripts/tidal/common.sh**: Bind-mounted at `/common.sh` to override the image's baked-in copy. Writes ALSA config to `/tmp/asound.conf` (via `ALSA_CONFIG_PATH`) with system config include for read-only container support
- **scripts/tidal/tidal-meta-bridge.sh**: Runs inside tidal-connect container, scrapes tmux output from `speaker_controller_application` TUI, writes JSON to `/audio/tidal-metadata.json`
- **Metadata**: `speaker_controller_application` (ifi companion binary) displays track info in a curses TUI. `tidal-meta-bridge.sh` scrapes this via tmux → writes `/audio/tidal-metadata.json` → `meta_tidal.py` (in snapserver at `/usr/share/snapserver/plug-ins/`) polls the file and forwards to snapserver via JSON-RPC. No album art (TUI doesn't expose artwork URLs). May cause duplicate mDNS entry in Tidal app
- **Security**: Runs as root (proprietary binary), `read_only: true` with tmpfs at `/tmp` and `/config`, `cap_drop: ALL` + `DAC_OVERRIDE` (writes FIFOs owned by PUID)
- **Constraints**: ARM only (Pi 3/4/5), no x86_64 support. No OAuth — users cast from the Tidal mobile/desktop app

## Conventions

- **Docker images**: snapMULTI images use the pinned `image_set` from `release-manifest.json` (Docker Hub, built in CI when `requires_image_rebuild=true`) + `lollonet/snapmulti-tidal:<image-set>` (ARM only) + `ghcr.io/devgianlu/go-librespot:v0.10.8` (upstream) + `ghcr.io/jcorporation/mympd/mympd:26.1.3` (upstream)
- **Multi-arch**: linux/amd64 (studio) + linux/arm64 (ci-runner-x86), native builds on self-hosted runners
- **Config paths**: all config in `config/`, all scripts in `scripts/`, shared libs in `scripts/common/`
- **Deployment**: tag push (`v*`) triggers build → manifest → deploy
- **Release gate**: every tag requires `device-smoke.sh --both` green on real Pi (ADR-005)
- **Git workflow**: always use PRs, never push directly to main unless explicitly requested
- **Audio format**: 44100:16:2 (44.1kHz, 16-bit, stereo) across all sources
- **CI gates**: shellcheck on all `scripts/**/*.sh`, docker-compose syntax, server+client bash tests, changelog guard, docs check (run all but the bash tests locally with `scripts/ci/gate.sh`)
- **Debian support**: trixie (primary, current Raspberry Pi OS) + bookworm (Imager "Legacy"); Docker CE comes from the matching per-codename repo (`docker_repo_codename` in `scripts/common/install-docker.sh`)
- **Console display**: ASCII-only for `/dev/tty1` output — PSF fonts lack Unicode symbols (✓▶○⠋). Use `[x]`/`[>]`/`[ ]` and `|/-\` spinner

## Quality gate

Run `scripts/ci/gate.sh` before pushing. It stops at the first failure and exits 1 with `ERROR: required tool '<tool>' not found in PATH` if a tool is missing — a missing tool is never skipped. A tool at a version other than its CI pin (shellcheck, hadolint, ruff, Python) also stops it, with `ERROR: <tool> <found> found, CI pins <pin>`. Order: `docker compose --env-file /dev/null config --quiet` (offline; no env file is read, every Compose variable has a default), shellcheck, hadolint, ruff check + format, pytest (`tests/`, `client/tests/`), changelog guard, docs check. Bash 3.2 and 5 both run it. The bash test suites (`tests/test_*.sh`) run in CI only.

- **Changelog guard** (`scripts/ci/check-changelog.sh`): a branch that changes code (anything but `*.md`, `docs/**`, `LICENSE*`) must change `CHANGELOG.md`. Otherwise one commit message needs the line `Changelog: none (<reason>)` with a non-empty reason; use it for the second open PR that defers its entry. A file moved into `docs/` still counts as code (renames are not followed). Base ref: `--base`, `CHANGELOG_BASE_REF` or `GATE_BASE_REF`, else `origin/main`, else `main`. By default it checks local work (commits plus tracked working-tree changes); `--head <ref>` / `CHANGELOG_HEAD_REF` checks only the commits up to `<ref>` and reads `CHANGELOG.md` from it, ignoring uncommitted edits — the pre-push hook uses it on each pushed commit. CI runs it on pull requests, except Dependabot's.
- **Docs check** (`scripts/ci/check-docs.sh`, rules in `scripts/ci/check_docs.py`): over `README*.md`, `CLAUDE.md`, `client/CLAUDE.md` and `docs/**/*.md` it checks that relative links resolve, that cited repo paths (`scripts/`, `tests/`, `.github/`, `docker/`, `client/`, `docs/`, `contrib/`, `CONTROL.yaml`, `CHANGELOG.md`, `docker-compose.yml`) exist (env files are never touched: a cited `.env*` path is not checked; a document with a sensitive name — `.env*`, `auth.json`, `credentials*`, `*secret*`, `*.pem`, `*.key` — or a symlinked one is skipped, never opened), and that `README.md`, `CONTRIBUTING.md` and every `docs/*.md` have a `*.it.md` twin. `docs/adr/` and `docs/decisions/` are history: only their links are checked, and they have no Italian twin.
- **Not applicable here**: Python typecheck (`mypy`/`pyright`) — the Python is a few stdlib-only scripts and tests, checked by ruff; Bash formatting (`shfmt`) — the project lints with shellcheck only; generated documents — no Markdown is generated from code (`scripts/dev/regenerate-smoke-tones.sh` writes WAV fixtures). If a generated document is added, regenerate it in `gate.sh` and verify it with `git diff --exit-code`.

## Non-goals

Explicitly out of scope — refuse scope-creep PRs that propose any of these without first opening an architectural discussion:

- **Custom Linux distribution.** Use Raspberry Pi OS (Debian) + cloud-init. No Buildroot, no Yocto, no custom OS.
- **Custom PCB / proprietary hardware.** Pi 3/4/5 + commodity HATs only.
- **Vendor cloud / hosted services.** No snapMULTI account system, telemetry endpoint, or hosted control plane. Everything runs on the user's LAN.
- **Public-WAN deployment without an operator-managed reverse proxy and authentication.** The security model assumes a trusted LAN; exposing snapMULTI ports on the public internet is the operator's responsibility, not a product feature.
- **In-place upgrade workflow for ordinary users.** The supported path is reflash-first ([DEC-003](docs/decisions/DEC-003-reflash-only-updates.md)); manual `ro-mode disable` + `git pull` is documented for advanced users but not officially supported as an upgrade UX.
- **Unified UI replacing snapweb + myMPD + metadata-service.** The project federates existing tools; building a new web app is years of work with dubious ROI.
- **AI / voice assistants / DSP / spatial audio / room correction.** Audio enhancement belongs in the amp or a dedicated DSP upstream of snapMULTI.
- **Marketplace plugin system for sources.** Sources are pinned in `config/snapserver.conf` + `docker-compose.yml`. Adding a source is a deliberate architectural change, not user-configurable.
- **Multi-site / fleet enterprise orchestration.** snapMULTI is per-LAN. Multi-site = different product.
- **First-class support for boards outside Pi 3/4/5.** Rock 5 / Banana Pi M5 / x86 server are best-effort on the manual deploy path only — never wired into `prepare-sd.sh` or guaranteed by smoke gate.
- **Commercial support / SLA / paid licenses / CLA.** Project is GPL-3.0 community-maintained. No commercial offering, no contributor license agreement.

When a contributor proposes one of these, point to this section and ask for the underlying problem — there is usually a less-invasive way to solve it within scope.

## Second-brain note

Applies on the maintainer's machine, where `~/Code/second-brain/notes/snapmulty.md` exists: the note that records where this project stands. Elsewhere, skip this section.

- Work is done when the note describes the commit merged into `main`. Whoever merges a PR into `main`, or closes the work after the merge, runs `git fetch origin` here and updates the note following «Riallineare le note indietro» in `~/Code/second-brain/AGENTS.md`, moving the git source of «Stato» to the tip of `origin/main` that contains the merge. If the PR is still open, say so in the reply as a step to do after the merge.
- Check: `python3 <checkout>/scripts/drift.py`, where `<checkout>` is the second-brain checkout in which you edited the note; the `snapMULTY` row reads «allineata». Exit code 1 is normal when other notes are behind: only this row counts.
- Edit the note on a `feature/` branch of second-brain, never on `main`. Only the maintainer sets priority. No secrets or third-party personal data in the note.
