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
# - device-smoke checks the satellite stack when its .env exists

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PREP="$PROJECT_DIR/scripts/prepare-sd.sh"
PS1_FILE="$PROJECT_DIR/scripts/prepare-sd.ps1"
FIRSTBOOT="$PROJECT_DIR/scripts/firstboot.sh"
SMOKE="$PROJECT_DIR/scripts/device-smoke.sh"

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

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
assert_in "$PREP" 'install_profile_supports_tidal_satellite "\$INSTALL_TYPE"' "prepare-sd.sh asks only when the profile supports it"
assert_in "$FIRSTBOOT" '! install_profile_supports_tidal_satellite "\$INSTALL_TYPE"' "firstboot rejects the key on other profiles"

echo
echo "=== firstboot ==="
assert_in "$FIRSTBOOT" 'sanitize_hostname "\$\(install_conf_get TIDAL_SATELLITE_SERVER' "firstboot sanitizes the key"
assert_in "$FIRSTBOOT" 'verify_compose_stack .*"tidal-satellite"' "firstboot verifies the satellite stack"
assert_in "$FIRSTBOOT" 'pull_compose_images ' "firstboot pulls through the shared puller (retry, disk check)"
sat_line=$(grep -n 'run_checkpointed_phase "tidal-satellite"' "$FIRSTBOOT" | head -1 | cut -d: -f1)
ro_line=$(grep -n 'setup_readonly_fs "\$RO_MODE_SCRIPT"' "$FIRSTBOOT" | head -1 | cut -d: -f1)
if [[ -n "$sat_line" && -n "$ro_line" && "$sat_line" -lt "$ro_line" ]]; then
    ok "satellite starts before overlayroot is armed (line $sat_line < $ro_line)"
else
    ko "satellite step must come before setup_readonly_fs (sat=$sat_line ro=$ro_line)"
fi

echo
echo "=== device-smoke ==="
assert_in "$SMOKE" '^SATELLITE_ROOT="\$\{SATELLITE_ROOT:-/opt/tidal-satellite\}"$' "device-smoke looks in /opt/tidal-satellite"
assert_in "$SMOKE" 'detect_dir "" tidal-connect "\$SATELLITE_ROOT/contrib/tidal-satellite"' "device-smoke finds a configured satellite"
assert_in "$SMOKE" 'fail_check "tidal-satellite: \$SATELLITE_ROOT has a \.env but' "device-smoke fails on a broken satellite install"
assert_in "$SMOKE" 'check_compose_stack "\$SATELLITE_DIR/docker-compose.yml" "tidal-satellite"' "device-smoke checks the satellite stack"

echo
echo "=== manual-install paths ==="
DEPLOY="$PROJECT_DIR/scripts/deploy.sh"
SETUP="$PROJECT_DIR/client/common/scripts/setup.sh"
# The state backup sources boot-write.sh from /usr/local/lib/snapmulti:
# deploy.sh must install it before the backup script and its units.
lib_line=$(grep -nF 'install -D -m 0644 "$bk_dir/boot-write.sh" /usr/local/lib/snapmulti/boot-write.sh' "$DEPLOY" | head -1 | cut -d: -f1)
if [[ "$(grep -A3 -F "elif grep -q 'boot-write\\.sh' \"\$backup_src\"; then" "$DEPLOY")" == *'return 0'* ]]; then
    ok "deploy.sh skips the state backup when a bundle lacks boot-write.sh"
else
    ko "deploy.sh must skip, not abort, when a bundle lacks boot-write.sh"
fi
bk_line=$(grep -nF 'install -m 0755 "$backup_src" "$backup_dst"' "$DEPLOY" | head -1 | cut -d: -f1)
if [[ -n "$lib_line" && -n "$bk_line" && "$lib_line" -lt "$bk_line" ]]; then
    ok "deploy.sh installs boot-write.sh before the state backup"
else
    ko "deploy.sh must install boot-write.sh before the state backup (lib=$lib_line backup=$bk_line)"
fi
# The cgroup tokens are repaired on every run, not only when
# cgroup_enable=memory is absent.
for f in "$DEPLOY" "$SETUP"; do
    if grep -qE 'grep -q "?cgroup_enable=memory' "$f"; then
        ko "${f##*/} gates cmdline_ensure_memory_cgroup on cgroup_enable=memory alone"
    else
        ok "${f##*/} always runs cmdline_ensure_memory_cgroup"
    fi
done
pull_line=$(grep -n 'pull_compose_images log_progress' "$SETUP" | head -1 | cut -d: -f1)
drop_line=$(grep -nF "docker inspect \"\$_c\" --format '{{.HostConfig.Memory}}'" "$SETUP" | head -1 | cut -d: -f1)
if [[ -n "$pull_line" && -n "$drop_line" && "$drop_line" -gt "$pull_line" ]] \
    && grep -qF 'for _c in $(docker compose ps -aq' "$SETUP"; then
    ok "setup.sh drops its unlimited containers only after the pull"
else
    ko "setup.sh must drop unlimited containers of its own project, after the pull (pull=$pull_line drop=$drop_line)"
fi
if grep -qF 'install -D -m 644 "$COMMON_MODULE_DIR/env-reader.sh" "$INSTALL_DIR/scripts/common/env-reader.sh"' "$SETUP"; then
    ok "setup.sh installs env-reader.sh for display-detect.sh"
else
    ko "setup.sh does not install env-reader.sh for display-detect.sh"
fi

echo
echo "Results: $pass passed, $fail failed"
exit $(( fail > 0 ? 1 : 0 ))
