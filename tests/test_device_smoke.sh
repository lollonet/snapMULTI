#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE_SH="$SCRIPT_DIR/../scripts/device-smoke.sh"

pass=0
fail=0

assert_contains() {
    local haystack="$1" needle="$2" desc="$3"
    if grep -qF -- "$needle" <<<"$haystack"; then
        echo "  PASS: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc (missing '$needle')"
        fail=$((fail + 1))
    fi
}

assert_rc() {
    local actual="$1" expected="$2" desc="$3"
    if [[ "$actual" == "$expected" ]]; then
        echo "  PASS: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc (got $actual, expected $expected)"
        fail=$((fail + 1))
    fi
}

MOCK_BIN="$(mktemp -d)"
TMP_SERVER="$(mktemp -d)"
TMP_CLIENT="$(mktemp -d)"
trap 'rm -rf "$MOCK_BIN" "$TMP_SERVER" "$TMP_CLIENT"' EXIT

touch "$TMP_SERVER/docker-compose.yml" "$TMP_CLIENT/docker-compose.yml"

cat > "$MOCK_BIN/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == "info" ]]; then
    echo "${MOCK_DOCKER_DRIVER:-overlayfs}"
    exit 0
fi
if [[ "$1" == "compose" ]]; then
    shift
    while [[ "${1:-}" == "-f" ]]; do shift 2; done
    case "${1:-} ${2:-} ${3:-}" in
        "config --services "*|"config --services ")
            case "${MOCK_STACK:-server}" in
                server) printf 'snapserver\nmpd\n' ;;
                client) printf 'snapclient\nfb-display\n' ;;
            esac
            ;;
        "config --format json")
            case "${MOCK_STACK:-server}" in
                server) printf '{"services":{"snapserver":{"healthcheck":{"test":["CMD","true"]}},"mpd":{"healthcheck":{"test":["CMD","true"]}}}}' ;;
                client) printf '{"services":{"snapclient":{"healthcheck":{"test":["CMD","true"]}},"fb-display":{"healthcheck":{"test":["CMD","true"]}}}}' ;;
            esac
            ;;
        "ps --status running")
            seq 1 "${MOCK_RUNNING:-2}" | sed 's/.*/id&/'
            ;;
        "ps -q "*|"ps -q ")
            case "${MOCK_STACK:-server}" in
                server) printf 'snapserver\nmpd\n' ;;
                client) printf 'snapclient\nfb-display\n' ;;
            esac
            ;;
    esac
    exit 0
fi
if [[ "$1" == "inspect" ]]; then
    shift
    if [[ "${1:-}" == "--format" ]]; then
        shift 2
    fi
    for arg in "$@"; do
        case "$arg" in
            snapserver|mpd|snapclient|fb-display)
                echo "healthy"
                ;;
            *)
                echo "healthy"
                ;;
        esac
    done
    exit 0
fi
exit 0
MOCK
chmod +x "$MOCK_BIN/docker"

cat > "$MOCK_BIN/systemctl" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
    is-enabled|is-active) exit 0 ;;
esac
exit 0
MOCK
chmod +x "$MOCK_BIN/systemctl"

# findmnt on /: overlay when MOCK_OVERLAY=1, else ext4; any other target unmounted.
cat > "$MOCK_BIN/findmnt" <<'MOCK'
#!/usr/bin/env bash
[[ "${*: -1}" == "/" ]] || exit 1
if [[ "${MOCK_OVERLAY:-0}" == "1" ]]; then fs=overlay src=overlayroot; else fs=ext4 src=/dev/mmcblk0p2; fi
case "$*" in
    *SOURCE*) echo "$src $fs rw,noatime" ;;
    *FSTYPE*) echo "$fs" ;;
    *) echo "/ $src $fs rw,noatime" ;;
esac
MOCK
chmod +x "$MOCK_BIN/findmnt"

cat > "$MOCK_BIN/hostname" <<'MOCK'
#!/usr/bin/env bash
echo pi-server
MOCK
chmod +x "$MOCK_BIN/hostname"

cat > "$MOCK_BIN/uptime" <<'MOCK'
#!/usr/bin/env bash
echo "up 5 minutes"
MOCK
chmod +x "$MOCK_BIN/uptime"

# Mock Linux-only commands as no-op exits: absent binaries make `$(cmd …)` exit 127, which `set -e` propagates and kills device-smoke before assertions run.
for _linux_only_cmd in journalctl ip ss vcgencmd chronyc dig arping \
                       avahi-browse nm-online nmcli tc sysctl lsmod \
                       free lscpu; do
    cat > "$MOCK_BIN/$_linux_only_cmd" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
    chmod +x "$MOCK_BIN/$_linux_only_cmd"
done
unset _linux_only_cmd

echo "Testing device-smoke.sh..."

# SMOKE_SKIP_NETWORK=1 bypasses real-network + Linux-only probes inside device-smoke.sh; production paths must NOT set it.
output="$(
    PATH="$MOCK_BIN:$PATH" \
    MOCK_OVERLAY=1 \
    MOCK_DOCKER_DRIVER=fuse-overlayfs \
    MOCK_STACK=server \
    SMOKE_SKIP_NETWORK=1 \
    bash "$SMOKE_SH" --server --server-dir "$TMP_SERVER" 2>&1
)"
rc=$?
assert_rc "$rc" "0" "server mode passes with overlayroot + fuse-overlayfs"
assert_contains "$output" "Mode: server" "reports selected mode"
assert_contains "$output" "Smoke check passed" "reports passing summary"
assert_contains "$output" "server: 2/2 running, 2/2 healthy" "reports compose counts"
assert_contains "$output" "SMOKE_SKIP_NETWORK=1" "skip flag is visible in log so the run is identifiable"

set +e
output="$(
    PATH="$MOCK_BIN:$PATH" \
    MOCK_OVERLAY=0 \
    MOCK_DOCKER_DRIVER=fuse-overlayfs \
    MOCK_STACK=client \
    SMOKE_SKIP_NETWORK=1 \
    bash "$SMOKE_SH" --client --client-dir "$TMP_CLIENT" 2>&1
)"
rc=$?
set -e
assert_rc "$rc" "1" "client mode fails on writable root + fuse-overlayfs"
assert_contains "$output" "writable root but Docker driver is fuse-overlayfs" "reports overlay mismatch"

# A satellite .env without a usable compose file is a broken install.
TMP_SAT="$(mktemp -d)"
mkdir -p "$TMP_SAT/contrib/tidal-satellite"
echo "TIDAL_RELAY_SERVER=192.0.2.10" > "$TMP_SAT/contrib/tidal-satellite/.env"
set +e
output="$(
    PATH="$MOCK_BIN:$PATH" \
    MOCK_OVERLAY=1 \
    MOCK_DOCKER_DRIVER=fuse-overlayfs \
    MOCK_STACK=server \
    SMOKE_SKIP_NETWORK=1 \
    SATELLITE_ROOT="$TMP_SAT" \
    bash "$SMOKE_SH" --server --server-dir "$TMP_SERVER" 2>&1
)"
rc=$?
set -e
rm -rf "$TMP_SAT"
assert_rc "$rc" "1" "broken satellite install fails the smoke check"
assert_contains "$output" "tidal-satellite: $TMP_SAT has a .env but its compose file is missing or invalid" "reports the broken satellite"

echo ""
if [[ "$fail" -gt 0 ]]; then
    echo "FAILED: $fail tests failed, $pass passed"
    exit 1
fi
echo "All $pass tests passed!"
