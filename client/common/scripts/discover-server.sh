#!/usr/bin/env bash
# Monitor snapserver IP and (re)point snapclient at a healthy one.
#
# Profile applicability: this script ships only with the CONTAINERISED
# client paths — INSTALL_TYPE=client (Pi 3/4/5) and INSTALL_TYPE=both.
# INSTALL_TYPE=client-native (Pi Zero 2W) PRUNES this file in
# setup-zero2w.sh during install: snapclient on Pi Zero 2W uses
# libavahi-client's built-in mDNS autodiscovery instead of this
# state machine (no TCP probing, no anti-flapping — acceptable
# trade-off for the headless single-room use case, documented in
# docs/HARDWARE.md). So the `_is_both_mode` check below is reachable
# only on non-Zero-2W hosts; on Pi Zero 2W the file is absent and
# snapclient-discover.timer is also absent (no caller exists).
#
# Boot mode:  ExecStartPre (no args) — keeps the configured server while it
#             answers or is still advertised; otherwise picks one (or
#             127.0.0.1 in both mode).
# Watch mode: timer (--watch) — only acts when the current server is unreachable,
#             then prefers an mDNS-discovered server *different* from the dead one
#             so flapping back to the original is impossible.
#
# Failover semantics:
#   1. If current SNAPSERVER_HOST answers TCP on 1704 → no-op (cheap probe ~5ms).
#   2. If current is unreachable → mDNS scan; pick any IPv4 different from current.
#   3. Update .env and `docker compose up -d` so the new SNAPSERVER_HOST is
#      actually re-read into the container (compose restart does NOT re-read .env).
#
# "Both" mode: SNAPSERVER_HOST=127.0.0.1 (local server always wins).
set -euo pipefail

ENV_FILE="/opt/snapclient/.env"
LAST_IP_FILE="/run/snapclient-server-ip"
SNAPSERVER_PORT="${SNAPSERVER_PORT:-1704}"
WATCH_MODE=false
[[ "${1:-}" == "--watch" ]] && WATCH_MODE=true

# Single tagged logger. MUST write to stderr — functions like
# _pick_failover_ipv4 are invoked in command substitution (`host=$(...)`),
# which captures stdout. Logging on stdout would pollute the captured value
# with [discover] lines and break the IP regex match. systemd captures both
# streams into journald, so the [discover] tag is still grep-able via
# `journalctl -u snapclient-discover.service`.
_log() { echo "[discover] $*" >&2; }

# "Both" mode: local snapserver always wins. Detect via install.conf
# (single source of truth — set by prepare-sd.sh).
_is_both_mode() {
    local conf
    for conf in /boot/firmware/snapmulti/install.conf /boot/snapmulti/install.conf; do
        if grep -q '^INSTALL_TYPE=both' "$conf" 2>/dev/null; then return 0; fi
    done
    return 1
}

# Read current SNAPSERVER_HOST from .env.
_current_host() {
    grep "^SNAPSERVER_HOST=" "$ENV_FILE" 2>/dev/null | cut -d= -f2 || true
}

# TCP probe of host:port with 3s deadline. Bash /dev/tcp is enough — no
# need for nc/curl in the host. Returns 0 if reachable, 1 otherwise.
_tcp_alive() {
    local host="$1" port="$2"
    [[ -n "$host" && -n "$port" ]] || return 1
    timeout 3 bash -c ">/dev/tcp/$host/$port" 2>/dev/null
}

# Run `docker compose up -d`, capture every output line into journald,
# return docker's rc. `|| compose_rc=$?` MUST be outside the pipe: bash's
# left-pipe runs in a subshell, so any assignment there does not propagate
# to the parent scope. With `set -o pipefail` (already active) the
# pipeline's exit code is the rightmost non-zero, so docker's failure
# makes the whole pipeline fail and the assignment captures it correctly.
_compose_up() {
    local reason="${1:-up -d}"
    _log "$reason — running up -d"
    local compose_rc=0
    if cd /opt/snapclient; then
        docker compose up -d 2>&1 | while IFS= read -r _line; do
            _log "compose: $_line"
        done || compose_rc=$?
        [[ "$compose_rc" -ne 0 ]] && _log "up -d failed (rc=$compose_rc), will retry next cycle"
    else
        _log "cd /opt/snapclient failed, cannot run up -d"
        compose_rc=1
    fi
    return "$compose_rc"
}

# Apply SNAPSERVER_HOST=$1 to .env and recreate snapclient so the new value
# takes effect. `docker compose restart` does NOT re-read .env — the container
# would come back up with the previous SNAPSERVER_HOST, so failover would
# silently fail. `up -d` re-evaluates compose+env and recreates only when the
# effective config differs.
_apply_server() {
    local new_ip="$1"
    local current
    current=$(_current_host)
    if [[ "$new_ip" == "$current" ]]; then
        return 1  # no change
    fi
    # `sed -i s/.../...` returns 0 even when no line matches — only fails on
    # write errors. Use a presence check to decide between replace and append,
    # otherwise a missing SNAPSERVER_HOST= line would be silently never added.
    if grep -q '^SNAPSERVER_HOST=' "$ENV_FILE" 2>/dev/null; then
        sed -i "s|^SNAPSERVER_HOST=.*|SNAPSERVER_HOST=$new_ip|" "$ENV_FILE"
    else
        echo "SNAPSERVER_HOST=$new_ip" >> "$ENV_FILE"
    fi
    _log "server at $new_ip (was: ${current:-empty})"
    echo "$new_ip" > "$LAST_IP_FILE"
    if $WATCH_MODE; then
        _compose_up "applying new server $new_ip"
    fi
    return 0
}

# Both-mode shortcut: pin to 127.0.0.1 and exit.
if _is_both_mode; then
    if _apply_server "127.0.0.1"; then
        _log "local snapserver pinned (both mode)"
    else
        _log "local snapserver, using 127.0.0.1"
    fi
    exit 0
fi

# Discover IPv4 advertisers on _snapcast._tcp via avahi-browse.
# Snapclient's built-in Avahi can pick IPv6 link-local addresses which
# don't work inside Docker containers (scope ID mismatch), so we run
# discovery on the host and pass the IPv4 result to the container.
#
# avahi-browse -rpt format (semicolon-separated):
#   =;iface;IPv4;name;type;domain;hostname;address;port;txt   ← fully resolved
#   +;iface;IPv4;name;type;domain                              ← PTR-only (rejected)
# We require a resolved line (`=`) AND a numeric port in $9 — strict-client
# parity (Python zeroconf, dns-sd) reject anything without complete SRV.
_discover_all_ipv4() {
    if command -v avahi-browse &>/dev/null; then
        timeout 10 avahi-browse -rpt _snapcast._tcp 2>/dev/null \
            | awk -F';' '/^=/ && $3=="IPv4" && $9 ~ /^[0-9]+$/ {print $8}' \
            | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
            | sort -u
    fi
}

# Pick an IPv4 different from $1 if any. On initial boot $current is empty,
# so the loop's "$ip == $current" check is never true and the first discovered
# IP is selected by the loop itself. The fallback below is only reached when
# all discovered IPs equal the (presumed dead) current — i.e. Avahi cache
# stale entry is the only result. We return that single IP so the caller
# can log a "no failover available" situation rather than failing silently.
#
# Optional $2: an already-fetched discovery list (avoids a second 10 s
# avahi-browse when the caller has just scanned).
_pick_failover_ipv4() {
    local current="$1"
    local all="${2:-}"
    [[ -n "$all" ]] || all=$(_discover_all_ipv4)
    if [[ -z "$all" ]]; then
        _log "mDNS returned no servers"
        return 1
    fi
    _log "mDNS results: $(echo "$all" | tr '\n' ',' | sed 's/,$//')"
    local ip
    while IFS= read -r ip; do
        [[ -z "$ip" || "$ip" == "$current" ]] && continue
        _log "selecting $ip (different from current ${current:-<none>})"
        echo "$ip"
        return 0
    done <<< "$all"
    # All discovered IPs match the (dead) current — only stale cache entry
    # remains visible. Return it so caller's _apply_server short-circuits
    # with no-change and we log the situation.
    local first
    first=$(echo "$all" | head -1)
    _log "no alternative to ${current:-<none>} — only stale entry returned: $first"
    echo "$first"
}

# Boot-mode server choice. Sticky: keep the configured server while it is
# still usable, so with two snapservers advertised the client does not hop
# to the other one on every reboot (_pick_failover_ipv4 deliberately
# prefers a *different* IP — right for watch-mode failover, wrong at boot).
#   1. current answers TCP             → keep it
#   2. current still advertised (mDNS) → keep it (the server may still be
#      booting; the 60 s watch timer fails over if it stays dead)
#   3. otherwise                       → failover pick from the same scan
# Prints the chosen IPv4; returns 1 when nothing usable was found.
_choose_boot_server() {
    local current="$1"
    if [[ -n "$current" ]] && _tcp_alive "$current" "$SNAPSERVER_PORT"; then
        _log "$current:$SNAPSERVER_PORT alive at boot, keeping current server"
        echo "$current"
        return 0
    fi
    local all
    all=$(_discover_all_ipv4)
    if [[ -n "$current" && -n "$all" ]] && grep -qxF "$current" <<< "$all"; then
        _log "$current still advertised via mDNS (not answering yet), keeping current server"
        echo "$current"
        return 0
    fi
    _pick_failover_ipv4 "$current" "$all"
}

# True when the operator deliberately stopped the client stack:
# `systemctl stop snapclient` leaves the oneshot unit "inactive" (its
# ExecStop runs `compose stop`). "failed"/"activating" are not a stop —
# Restart=on-failure owns those. A unit that is not installed (no
# systemd, manual compose deploy) never counts as stopped.
_snapclient_unit_stopped() {
    command -v systemctl &>/dev/null || return 1
    systemctl cat snapclient.service &>/dev/null || return 1
    [[ "$(systemctl is-active snapclient.service 2>/dev/null || true)" == "inactive" ]]
}

# Reconcile container state with .env. Two failure modes covered:
#   1. Env drift — container.Config.Env SNAPSERVER_HOST != .env SNAPSERVER_HOST
#      (legacy `docker compose restart` bug, manual .env edit, out-of-band).
#      Trust .env, recreate via up -d.
#   2. Container exists but never came up or died abnormally — e.g. previous
#      up -d created the container then failed at start (state "created"),
#      or it was OOM-killed. Without this retry, the device is silently
#      audio-dead while subsequent cycles see no env drift and exit early.
# A deliberate stop is left alone: unit inactive (`systemctl stop
# snapclient`), or a clean stop exit code — 0, or 143/137 (SIGTERM/SIGKILL
# as sent by `docker compose stop` / `docker stop`). restart: unless-stopped
# already restarts genuine crashes, so a non-OOM 137/143 that is still
# "exited" here is far more likely a manual stop than a fault.
# Whenever the container is not running, signal caller to skip remaining checks.
_reconcile_container_env() {
    local env_host container_host inspect status exit_code oom
    env_host=$(_current_host)
    [[ -n "$env_host" ]] || return 0

    if _snapclient_unit_stopped; then
        _log "snapclient.service inactive (stopped by operator) — not touching containers"
        return 1
    fi

    # One inspect per timer tick: line 1 is the state, the rest is the
    # container environment.
    inspect=$(docker inspect snapclient \
        --format '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}{{range .Config.Env}}{{println}}{{.}}{{end}}' \
        2>/dev/null || true)
    read -r status exit_code oom <<< "${inspect%%$'\n'*}" || true
    [[ -n "$status" ]] || return 0  # missing entirely — caller will discover

    if [[ "$status" != "running" ]]; then
        case "$status" in
            created|dead)
                _compose_up "container not running (state=$status)"
                ;;
            exited)
                if [[ "$oom" == "true" ]]; then
                    _compose_up "container OOM-killed (exit=$exit_code)"
                elif [[ "$exit_code" == "0" || "$exit_code" == "137" || "$exit_code" == "143" ]]; then
                    _log "container stopped cleanly (exit=$exit_code) — assuming deliberate stop, not restarting"
                else
                    _compose_up "container exited abnormally (exit=$exit_code)"
                fi
                ;;
            *)
                # restarting / paused / removing: docker (or the operator) owns it
                _log "container state=$status — leaving it to docker"
                ;;
        esac
        return 1
    fi

    container_host=$(awk -F= 'NR > 1 && /^SNAPSERVER_HOST=/ {print $2; exit}' <<< "$inspect")
    [[ -n "$container_host" ]] || return 0
    if [[ "$env_host" != "$container_host" ]]; then
        _compose_up "drift: container=$container_host, .env=$env_host"
        return 1
    fi
    return 0
}

# Watch mode: short-circuit when the current server is healthy. This avoids
# the flapping seen when avahi happens to return a different server first
# during a routine timer fire — we should only switch when the current is
# actually broken.
if $WATCH_MODE; then
    if ! _reconcile_container_env; then
        exit 0  # reconcile already acted — let next cycle do the rest
    fi
    current=$(_current_host)
    if [[ -n "$current" ]] && _tcp_alive "$current" "$SNAPSERVER_PORT"; then
        _log "$current:$SNAPSERVER_PORT alive, no scan"
        exit 0
    fi
    _log "${current:-<none>} unreachable, scanning mDNS for alternative..."
fi

# Boot mode: keep the current server while still usable, else pick one.
# Watch mode (current dead): scan and pick a *different* server.
current=$(_current_host)
if $WATCH_MODE; then
    host=$(_pick_failover_ipv4 "$current") || true
else
    host=$(_choose_boot_server "$current") || true
fi
if [[ -n "$host" && "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    if _apply_server "$host"; then
        $WATCH_MODE && _log "failover applied, snapclient recreated on $host"
    fi
else
    _log "no snapserver found via mDNS"
fi
