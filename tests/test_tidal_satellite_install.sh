#!/usr/bin/env bash
# Tidal satellite on a client SD install:
#
# - the staged client/tidal-satellite/ tree resolves every relative bind
#   mount of contrib/tidal-satellite/docker-compose.yml (../../scripts/tidal,
#   ../../config), so firstboot can run the compose file unchanged
# - get_tidal_satellite_config: Enter skips, a valid host is kept, an
#   invalid one is asked again
# - install.conf writers (bash + PowerShell) emit TIDAL_SATELLITE_SERVER
# - firstboot sanitizes the key, rejects it on non-client profiles, and
#   pulls with the shared puller, starts + verifies the satellite before
#   finalize arms overlayroot
# - install_profile_supports_tidal_satellite: client only
# - manual-install paths in deploy.sh / setup.sh
#
# Script blocks are cut out of the real files and run with the host and
# Docker commands stubbed, so a commented-out or neutered line fails.
# device-smoke's satellite check: test_device_smoke_compose_detect.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PREP="$PROJECT_DIR/scripts/prepare-sd.sh"
PS1_FILE="$PROJECT_DIR/scripts/prepare-sd.ps1"
FIRSTBOOT="$PROJECT_DIR/scripts/firstboot.sh"
DEPLOY="$PROJECT_DIR/scripts/deploy.sh"
SETUP="$PROJECT_DIR/client/common/scripts/setup.sh"

pass=0
fail=0

ok() { echo "  PASS: $1"; pass=$((pass + 1)); }
ko() { echo "  FAIL: $1"; fail=$((fail + 1)); }

assert_eq() {
    if [[ "$1" == "$2" ]]; then ok "$3"; else ko "$3 (got '$1', expected '$2')"; fi
}

# assert_in FILE PATTERN DESC — extended regex, so callers match stable
# tokens instead of whole source lines.
assert_in() {
    if grep -qE -- "$2" "$1"; then ok "$3"; else ko "$3 (no match for '$2' in ${1##*/})"; fi
}

# block FILE START END — the lines from the first match of START to the
# next match of END (sed regexes). A block that is gone fails the test.
block() {
    local out
    out=$(sed -n "/$2/,/$3/{p;/$3/q;}" "$1")
    if [[ -z "$out" ]]; then
        echo "FAIL: no block '$2' in ${1##*/}" >&2
        return 1
    fi
    printf '%s\n' "$out"
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
CALLS="$TMP/calls"
calls() { tr '\n' ';' < "$CALLS"; }

echo "=== staged tree resolves the satellite bind mounts ==="
# shellcheck source=../scripts/common/staging-manifest.sh
source "$PROJECT_DIR/scripts/common/staging-manifest.sh"
bundle="$TMP/client"
mkdir -p "$bundle"
for i in "${!STAGING_CLIENT_REQUIRED[@]}"; do
    case "${STAGING_CLIENT_REQUIRED_DESTS[$i]}" in
        tidal-satellite/*)
            stage_manifest_entry "${STAGING_CLIENT_REQUIRED[$i]}" "$bundle" \
                "${STAGING_CLIENT_REQUIRED_DESTS[$i]}" "true"
            ;;
    esac
done
compose_dir="$bundle/tidal-satellite/contrib/tidal-satellite"
if [[ -f "$compose_dir/docker-compose.yml" ]]; then
    ok "compose file staged at client/tidal-satellite/contrib/tidal-satellite/"
else
    ko "compose file not staged"
fi
mounts=$(grep -oE '^ *- \.\./\.\./[^:]+' "$compose_dir/docker-compose.yml" | sed -E 's/^ *- //' || true)
if [[ -z "$mounts" ]]; then
    ko "no ../../ bind mounts found in the satellite compose file"
fi
while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    if [[ -e "$compose_dir/$m" ]]; then ok "bind mount $m resolves"; else ko "bind mount $m missing in staged tree"; fi
done <<<"$mounts"

echo
echo "=== get_tidal_satellite_config ==="
# shellcheck disable=SC1090
source "$PROJECT_DIR/scripts/common/sanitize.sh"
eval "$(sed -n '/^get_tidal_satellite_config() {$/,/^}$/p' "$PREP")"
get_tidal_satellite_config < <(printf '\n') >/dev/null
assert_eq "$TIDAL_SATELLITE_SERVER" "" "Enter skips the satellite"
get_tidal_satellite_config < <(printf '192.168.63.3\n') >/dev/null
assert_eq "$TIDAL_SATELLITE_SERVER" "192.168.63.3" "IP is kept"
get_tidal_satellite_config < <(printf 'my server!\nnas.local\n') >/dev/null
assert_eq "$TIDAL_SATELLITE_SERVER" "nas.local" "invalid host is asked again"

echo
echo "=== install.conf writers ==="
assert_in "$PREP" '^TIDAL_SATELLITE_SERVER=\$TIDAL_SATELLITE_SERVER$' "prepare-sd.sh writes TIDAL_SATELLITE_SERVER"
# prepare-sd.ps1 is checked out with CRLF (.gitattributes eol=crlf).
assert_in "$PS1_FILE" '^TIDAL_SATELLITE_SERVER=\$TidalSatelliteServer'$'\r''?$' "prepare-sd.ps1 writes TIDAL_SATELLITE_SERVER"
assert_in "$PS1_FILE" "'client/tidal-satellite/contrib/tidal-satellite/docker-compose.yml'" "prepare-sd.ps1 verifies the staged satellite"
assert_in "$PROJECT_DIR/install.conf.template" '^TIDAL_SATELLITE_SERVER=$' "install.conf.template documents the key"

echo
echo "=== install_profile_supports_tidal_satellite ==="
# shellcheck source=../scripts/common/install-profile.sh
source "$PROJECT_DIR/scripts/common/install-profile.sh"
for t in client client-native server both ""; do
    expected=1; [[ "$t" == "client" ]] && expected=0
    rc=0; install_profile_supports_tidal_satellite "$t" || rc=$?
    assert_eq "$rc" "$expected" "profile '${t:-<empty>}' → rc $expected"
done
gate=$(block "$PREP" '^TIDAL_SATELLITE_SERVER=""$' '^fi$')
for t in client client-native server both; do
    expected=""; [[ "$t" == "client" ]] && expected="nas.local"
    got=$(
        get_tidal_satellite_config() { TIDAL_SATELLITE_SERVER="nas.local"; }
        INSTALL_TYPE="$t"
        eval "$gate" >/dev/null
        echo "$TIDAL_SATELLITE_SERVER"
    )
    assert_eq "$got" "$expected" "prepare-sd.sh asks '$t' only if it can run the satellite"
done

echo
echo "=== firstboot ==="
reject=$(block "$FIRSTBOOT" '^if .*install_profile_supports_tidal_satellite' '^fi$')
for spec in "server:nas.local:1" "both:nas.local:1" "client:nas.local:0" "server::0"; do
    IFS=: read -r t host expected <<<"$spec"
    rc=0
    (
        log_error() { :; }
        INSTALL_TYPE="$t"
        TIDAL_SATELLITE_SERVER="$host"
        eval "$reject"
    ) || rc=$?
    assert_eq "$rc" "$expected" "profile $t, server '${host:-<none>}' → exit $expected"
done

line=$(grep -E '^[[:space:]]*TIDAL_SATELLITE_SERVER=\$\(sanitize_hostname' "$FIRSTBOOT" || true)
got=$(
    install_conf_get() { echo 'nas.local; rm -rf /x'; }
    SNAP_BOOT="$TMP"
    TIDAL_SATELLITE_SERVER='not-read'
    eval "$line"
    echo "$TIDAL_SATELLITE_SERVER"
)
assert_eq "$got" "nas.localrm-rfx" "firstboot sanitizes the key"

phase=$(block "$FIRSTBOOT" '^_phase_tidal_satellite() {$' '^}$')
# run_phase ok|pullfail|verifyfail — sets rc; calls land in $CALLS.
run_phase() {
    local mode="$1" fb="$TMP/fb"
    rm -rf "$fb"
    mkdir -p "$fb/client/tidal-satellite/contrib/tidal-satellite" "$fb/common"
    echo "services: {}" > "$fb/client/tidal-satellite/contrib/tidal-satellite/docker-compose.yml"
    cat > "$fb/common/pull-images.sh" <<'STUB'
pull_compose_images() { echo pull >> "$CALLS"; [[ "$mode" != pullfail ]]; }
STUB
    : > "$CALLS"
    rc=0
    (
        set_module() { :; }
        log_info() { :; }
        log_error() { :; }
        docker() { echo "docker $*" >> "$CALLS"; }
        verify_compose_stack() { echo "verify $2" >> "$CALLS"; [[ "$mode" != verifyfail ]]; }
        CLIENT_DIR="$fb/client"
        SATELLITE_DIR="$fb/satellite"
        COMMON="$fb/common"
        TIDAL_SATELLITE_SERVER="nas.local"
        IMAGE_TAG="0.0.0-test"
        eval "$phase"
        _phase_tidal_satellite
    ) || rc=$?
}
run_phase ok
assert_eq "$rc" "0" "healthy satellite → install continues"
assert_eq "$(calls)" "pull;docker compose up -d;verify tidal-satellite;" "pull (shared puller), start, verify"
assert_eq "$(head -2 "$TMP/fb/satellite/contrib/tidal-satellite/.env")" \
    "$(printf 'TIDAL_RELAY_SERVER=nas.local\nIMAGE_TAG=0.0.0-test')" "satellite .env written"
run_phase pullfail
assert_eq "$rc" "1" "failed pull fails the install"
assert_eq "$(calls)" "pull;" "nothing started after a failed pull"
run_phase verifyfail
assert_eq "$rc" "1" "unhealthy satellite fails the install"

dispatch=$(block "$FIRSTBOOT" '^_phase_tidal_satellite() {$' '^# FINAL OPERATIONS' \
    | sed -n '/^if \[\[ -z "\$TIDAL_SATELLITE_SERVER" \]\]; then$/,/^fi$/p')
for host in "nas.local" ""; do
    mkdir -p "$TMP/disp/tidal-satellite"
    : > "$CALLS"
    (
        run_checkpointed_phase() { echo "$1 $3" >> "$CALLS"; }
        CLIENT_DIR="$TMP/disp"
        TIDAL_SATELLITE_SERVER="$host"
        eval "$dispatch"
    )
    if [[ -n "$host" ]]; then
        assert_eq "$(calls)" "tidal-satellite _phase_tidal_satellite;" "server named → phase runs"
    else
        assert_eq "$(calls)$([[ -e "$TMP/disp/tidal-satellite" ]] && echo staged)" "" \
            "no server → phase skipped, staged files removed"
    fi
done
sat_line=$(grep -nE '^[[:space:]]*run_checkpointed_phase "tidal-satellite"' "$FIRSTBOOT" | head -1 | cut -d: -f1)
ro_line=$(grep -nE '^[[:space:]]*setup_readonly_fs "\$RO_MODE_SCRIPT"' "$FIRSTBOOT" | head -1 | cut -d: -f1)
if [[ -n "$sat_line" && -n "$ro_line" && "$sat_line" -lt "$ro_line" ]]; then
    ok "satellite starts before overlayroot is armed (line $sat_line < $ro_line)"
else
    ko "satellite step must come before setup_readonly_fs (sat=$sat_line ro=$ro_line)"
fi

echo
echo "=== manual install: state backup ==="
# The backup script sources boot-write.sh from /usr/local/lib/snapmulti:
# deploy.sh must install it first, and skip the optional backup when a
# bundle needs the library but does not carry it.
backup_fn=$(block "$DEPLOY" '^install_snapmulti_state_restore() {$' '^}$')
run_backup_install() {  # full|nolib|selfcontained — sets rc and $CALLS
    local common="$TMP/proj/scripts/common"
    rm -rf "$TMP/proj"
    mkdir -p "$common"
    echo ': restore' > "$common/restore-snapmulti-state.sh"
    echo 'source /usr/local/lib/snapmulti/boot-write.sh' > "$common/backup-snapmulti-state.sh"
    [[ "$1" != full ]] || echo ': lib' > "$common/boot-write.sh"
    [[ "$1" != selfcontained ]] || echo ': own protocol' > "$common/backup-snapmulti-state.sh"
    : > "$CALLS"
    rc=0
    (
        set -euo pipefail
        install() { echo "${*: -1}" >> "$CALLS"; }
        systemctl() { :; }
        step() { :; }
        ok() { :; }
        warn() { :; }
        SCRIPT_DIR="$TMP/proj/scripts"
        PROJECT_ROOT="$TMP/proj"
        eval "$backup_fn"
        install_snapmulti_state_restore
    ) || rc=$?
}
restore_dst="/usr/local/sbin/restore-snapmulti-state"
lib_dst="/usr/local/lib/snapmulti/boot-write.sh"
backup_dst="/usr/local/bin/backup-snapmulti-state"
run_backup_install full
assert_eq "$rc $(calls)" "0 $restore_dst;$lib_dst;$backup_dst;" "library installed before the backup script"
run_backup_install nolib
assert_eq "$rc $(calls)" "0 $restore_dst;" "bundle without the library skips the backup"
run_backup_install selfcontained
assert_eq "$rc $(calls)" "0 $restore_dst;$backup_dst;" "self-contained backup script installs as before"

echo
echo "=== manual install: memory cgroup ==="
# The tokens are repaired on every run, not only when
# cgroup_enable=memory is absent.
cg_deploy=$(block "$DEPLOY" '# Enable cgroup memory controller for Docker resource limits on Pi' '^    ok "Docker ready"$')
cg_setup=$(block "$SETUP" '# Enable cgroup memory controller for Docker resource limits\.$' '^else$' | sed '$d')
run_cgroup() {  # BLOCK KERNEL_RC — sets rc; edits $TMP/cmdline.txt
    echo "console=tty1 cgroup_enable=memory cgroup_disable=memory" > "$TMP/cmdline.txt"
    rc=0
    (
        # shellcheck source=../scripts/common/cmdline-manager.sh
        source "$PROJECT_DIR/scripts/common/cmdline-manager.sh"
        cmdline_path() { echo "$TMP/cmdline.txt"; }
        kernel_rc="$2"
        memory_cgroup_active() { return "$kernel_rc"; }
        info() { :; }
        error() { :; }
        CMDLINE="$TMP/cmdline.txt"
        eval "cgroup_block() {
$1
}"
        cgroup_block
    ) >/dev/null 2>&1 || rc=$?
}
for name in deploy.sh setup.sh; do
    body="$cg_deploy"; [[ "$name" == setup.sh ]] && body="$cg_setup"
    run_cgroup "$body" 0
    assert_eq "$rc $(tr -d '\n' < "$TMP/cmdline.txt")" \
        "0 console=tty1 cgroup_enable=memory cgroup_memory=1" "$name repairs a half-set cmdline"
    run_cgroup "$body" 1
    assert_eq "$rc" "1" "$name stops while the running kernel has no memory cgroup"
done

echo
echo "=== manual install: setup.sh containers and libraries ==="
pull_block=$(block "$SETUP" '^if ! pull_compose_images log_progress' '^fi$')
run_pull() {  # PULL_RC — removed containers and restarts land in $CALLS
    : > "$CALLS"
    (
        pull_rc="$1"
        pull_compose_images() { return "$pull_rc"; }
        stop_progress_animation() { :; }
        log_progress() { :; }
        # `limited` and `unlimited` belong to this project, `foreign` does not.
        docker() {
            case "$*" in
                "compose ps -aq") printf 'limited\nunlimited\n' ;;
                "ps -aq"*) echo foreign ;;
                "inspect limited "*) echo 134217728 ;;
                "inspect "*) echo 0 ;;
                "rm -f "*) echo "rm $3" >> "$CALLS" ;;
            esac
        }
        systemctl() { [[ "$1" != restart ]] || echo "restart $2" >> "$CALLS"; }
        INSTALL_DIR="$TMP"
        eval "$pull_block"
    ) >/dev/null
}
run_pull 0
assert_eq "$(calls)" "rm unlimited;restart snapclient.service;" "after the pull, only its own unlimited container is dropped"
run_pull 1
assert_eq "$(calls)" "" "failed pull leaves the player alone"

lib_block=$(block "$SETUP" '^# display-detect\.sh sources env-reader\.sh' '^fi$')
got=$(
    install() { echo "$*"; }
    COMMON_MODULE_DIR="$TMP/src"
    INSTALL_DIR="$TMP/dst"
    eval "$lib_block"
)
assert_eq "$got" "-D -m 644 $TMP/src/env-reader.sh $TMP/dst/scripts/common/env-reader.sh" \
    "setup.sh installs env-reader.sh for display-detect.sh"

echo
echo "Results: $pass passed, $fail failed"
exit $(( fail > 0 ? 1 : 0 ))
