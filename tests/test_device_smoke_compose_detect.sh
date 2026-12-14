#!/usr/bin/env bash
# device-smoke.sh reads the Tidal satellite's compose file through Compose,
# not by matching text:
#   - a valid file is accepted whatever its indentation (4 spaces included)
#   - a file Compose rejects, or one without the tidal-connect service, or
#     a satellite whose compose cannot be run at all, fails the run in
#     --server, --client and --both
#   - in auto mode with nothing else installed, the broken satellite is
#     named before "No snapMULTI installation found"
#   - a healthy server passes --server whatever sits in the client dir
#
# `docker compose config` is the real one (it needs no daemon); `ps`,
# `inspect` and `info` are mocked. The script under test is a copy whose
# /opt paths point into the sandbox, so an install on the machine running
# the test is never looked at.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$SCRIPT_DIR/../scripts"

pass=0
fail=0
ok() { echo "  PASS: $1"; pass=$((pass + 1)); }
ko() { echo "  FAIL: $1"; fail=$((fail + 1)); }

REAL_DOCKER="$(command -v docker || true)"
if [[ -z "$REAL_DOCKER" ]] || ! "$REAL_DOCKER" compose version >/dev/null 2>&1; then
    echo "FAIL: this test needs the docker compose plugin (no daemon needed)"
    exit 1
fi

SBX="$(mktemp -d)"
trap 'rm -rf "$SBX"' EXIT
SMOKE="$SBX/repo/scripts/device-smoke.sh"
OPT="$SBX/opt"
SERVER="$OPT/snapmulti"
CLIENT="$OPT/snapclient"
SATELLITE="$OPT/tidal-satellite"
SAT_DIR="$SATELLITE/contrib/tidal-satellite"

# No scripts/smoke/ in the copy: the modules probe the host and are not
# what this test covers.
mkdir -p "$SBX/repo/scripts" "$SBX/bin"
cp -R "$SCRIPTS/common" "$SBX/repo/scripts/common"
sed "s#/opt/#$OPT/#g" "$SCRIPTS/device-smoke.sh" > "$SMOKE"

cat > "$SBX/bin/docker" <<MOCK
#!/usr/bin/env bash
real='$REAL_DOCKER'
MOCK
cat >> "$SBX/bin/docker" <<'MOCK'
[[ "$1" == info ]] && { echo overlayfs; exit 0; }
[[ "$1" == inspect ]] && { for a in "${@:4}"; do echo healthy; done; exit 0; }
[[ "$1" == ps ]] && exit 0
[[ "$1" == compose ]] || exit 0
[[ -z "${MOCK_NO_COMPOSE:-}" ]] || exit 1
if [[ "${2:-}" == -f && "${4:-}" == ps ]]; then
    # One fake container id (= service name) per service of the file.
    if [[ "${*: -1}" == -q ]]; then
        "$real" compose -f "$3" config --services
    else
        echo "${*: -1}"
    fi
    exit 0
fi
exec "$real" "$@"
MOCK

cat > "$SBX/bin/findmnt" <<'MOCK'
#!/usr/bin/env bash
[[ "${*: -1}" == "/" ]] || exit 1
case "$*" in
    *SOURCE*) echo "/dev/mmcblk0p2 ext4 rw" ;;
    *FSTYPE*) echo ext4 ;;
    *) echo "/ /dev/mmcblk0p2 ext4 rw" ;;
esac
MOCK
for cmd in systemctl hostname uptime journalctl ip ss vcgencmd chronyc dig \
           arping avahi-browse nm-online nmcli tc sysctl lsmod free lscpu; do
    printf '#!/bin/sh\nexit 0\n' > "$SBX/bin/$cmd"
done
chmod +x "$SBX/bin/"*

# write_compose DIR INDENT SERVICE... — a valid compose file indented by
# INDENT spaces per level, plus the .env that marks the install.
write_compose() {
    local dir="$1" pad svc
    pad=$(printf '%*s' "$2" '')
    shift 2
    mkdir -p "$dir"
    {
        echo "services:"
        for svc in "$@"; do
            printf '%s%s:\n' "$pad" "$svc"
            printf '%s%simage: example.invalid/x:1\n' "$pad" "$pad"
            printf '%s%shealthcheck:\n' "$pad" "$pad"
            printf '%s%s%stest: ["CMD", "true"]\n' "$pad" "$pad" "$pad"
        done
    } > "$dir/docker-compose.yml"
    echo "FIXTURE=1" > "$dir/.env"
}

write_malformed() {
    mkdir -p "$1"
    printf 'services:\n  %s:\n    image: [unterminated\n' "$2" > "$1/docker-compose.yml"
    echo "FIXTURE=1" > "$1/.env"
}

reset_installs() { rm -rf "$OPT"; mkdir -p "$OPT"; }

# run_smoke [ARGS...] — sets $out and $rc.
run_smoke() {
    rc=0
    out=$(PATH="$SBX/bin:$PATH" SMOKE_SKIP_NETWORK=1 \
        bash "$SMOKE" "$@" 2>&1) || rc=$?
}

expect() {  # RC NEEDLE DESC
    if [[ "$rc" == "$1" ]] && grep -qF -- "$2" <<<"$out"; then
        ok "$3"
    else
        ko "$3 (rc=$rc, wanted rc=$1 and '$2')"
        grep -E 'ERROR|FAIL|Mode:|running|Smoke' <<<"$out" | sed 's/^/        /' || true
    fi
}

SAT_MSG="tidal-satellite: $SATELLITE has a .env but its compose file is missing or invalid"

echo "=== satellite accepted ==="
for indent in 2 4; do
    reset_installs
    write_compose "$CLIENT" 2 snapclient
    write_compose "$SAT_DIR" "$indent" tidal-relay tidal-connect
    run_smoke --client
    expect 0 "tidal-satellite: 2/2 running" "$indent-space satellite compose is checked"
done

echo
echo "=== broken satellite fails every mode ==="
write_broken() {  # KIND
    case "$1" in
        malformed) write_malformed "$SAT_DIR" tidal-connect ;;
        # The text `  tidal-connect:` is present, the service is not.
        no-service)
            write_compose "$SAT_DIR" 2 tidal-relay
            printf 'x-note: |\n  tidal-connect:\n' >> "$SAT_DIR/docker-compose.yml"
            ;;
        no-file) mkdir -p "$SAT_DIR"; echo "FIXTURE=1" > "$SAT_DIR/.env" ;;
    esac
}
for kind in malformed no-service no-file; do
    for mode in --server --client --both; do
        reset_installs
        write_compose "$SERVER" 2 snapserver mpd
        write_compose "$CLIENT" 2 snapclient
        write_broken "$kind"
        run_smoke "$mode"
        expect 1 "$SAT_MSG" "$kind satellite fails $mode"
    done
done

reset_installs
write_compose "$SERVER" 2 snapserver mpd
write_compose "$SAT_DIR" 2 tidal-connect
MOCK_NO_COMPOSE=1 run_smoke --server
expect 1 "$SAT_MSG" "no usable docker compose → satellite is broken, not absent"

echo
echo "=== auto mode ==="
reset_installs
write_malformed "$SAT_DIR" tidal-connect
run_smoke
expect 1 "No snapMULTI installation found" "only a broken satellite → no installation found"
sat_line=$(grep -nF "$SAT_MSG" <<<"$out" | head -1 | cut -d: -f1 || true)
none_line=$(grep -nF "No snapMULTI installation found" <<<"$out" | head -1 | cut -d: -f1 || true)
if [[ -n "$sat_line" && -n "$none_line" && "$sat_line" -lt "$none_line" ]]; then
    ok "the broken satellite is named before 'No snapMULTI installation found'"
else
    ko "the broken satellite must be named first (satellite line=${sat_line:-none}, 'no installation' line=${none_line:-none})"
fi

echo
echo "=== server ==="
reset_installs
write_compose "$SERVER" 2 snapserver mpd
write_malformed "$CLIENT" snapclient
run_smoke --server
expect 0 "server: 2/2 running" "healthy server passes --server whatever the client dir holds"

echo
echo "Results: $pass passed, $fail failed"
exit $(( fail > 0 ? 1 : 0 ))
