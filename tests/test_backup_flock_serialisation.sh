#!/usr/bin/env bash
# Boot-partition writers share one protocol (scripts/common/boot-write.sh):
#
# - boot_write_lock takes a bounded flock on /run/snapmulti-boot-write.lock
#   before any remount, so a concurrent writer's EXIT remount,ro cannot
#   land mid-write (snapvideo 2026-05-29: state-backup's trap remounted
#   /boot/firmware ro and mpd-backup hit "Read-only file system").
# - each writer (backup-mpd, backup-snapmulti-state, save-diagnostics)
#   sources the helper, locks before boot_write_rw and restores on EXIT.
# - boot_write_restore puts the partition back ro only when it was ro
#   before (firstboot keeps it rw on purpose), and boot_write_rw fails
#   when the remount did not take.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SCRIPT_DIR/../scripts/common/boot-write.sh"
SCRIPTS=(
    "$SCRIPT_DIR/../scripts/common/backup-mpd.sh"
    "$SCRIPT_DIR/../scripts/common/backup-snapmulti-state.sh"
    "$SCRIPT_DIR/../scripts/common/save-diagnostics.sh"
)

pass=0
fail=0
ok() { echo "  PASS: $1"; pass=$((pass + 1)); }
ko() { echo "  FAIL: $1"; fail=$((fail + 1)); }

echo "=== boot-write.sh ==="
if grep -qF 'exec 9>"${SNAPMULTI_BOOT_LOCK:-/run/snapmulti-boot-write.lock}"' "$HELPER"; then
    ok "opens FD 9 on /run/snapmulti-boot-write.lock"
else
    ko "does not open FD 9 on /run/snapmulti-boot-write.lock"
fi
if grep -qE 'flock -w [0-9]+ 9' "$HELPER"; then
    ok "uses 'flock -w <timeout> 9' (bounded)"
else
    ko "missing 'flock -w <timeout> 9'"
fi

for f in "${SCRIPTS[@]}"; do
    name="$(basename "$f")"
    echo
    echo "=== $name ==="
    grep -qE 'source "\$_boot_write_lib"' "$f" && ok "sources boot-write.sh" || ko "does not source boot-write.sh"
    if grep -qE 'exec 9>|flock -w|mount -o remount' "$f"; then
        ko "keeps its own lock/remount code"
    else
        ok "no private lock/remount code"
    fi
    lock_line=$(grep -nE '^boot_write_lock ' "$f" | head -1 | cut -d: -f1)
    rw_line=$(grep -nE '^boot_write_rw ' "$f" | head -1 | cut -d: -f1)
    if [[ -n "$lock_line" && -n "$rw_line" && "$lock_line" -lt "$rw_line" ]]; then
        ok "lock (line $lock_line) precedes remount (line $rw_line)"
    else
        ko "lock not before remount (lock=$lock_line rw=$rw_line)"
    fi
    grep -qE 'trap .*boot_write_restore|^    boot_write_restore' "$f" \
        && ok "restores the partition on exit" || ko "does not call boot_write_restore on exit"
done

echo
echo "=== functional: restore follows the prior mount state ==="
SBX=$(mktemp -d)
trap 'rm -rf "$SBX"' EXIT
mkdir -p "$SBX/bin" "$SBX/boot"
# findmnt reports $SBX/state; mount flips it and logs the call.
cat > "$SBX/bin/findmnt" <<EOF
#!/bin/sh
cat "$SBX/state"
EOF
cat > "$SBX/bin/mount" <<EOF
#!/bin/sh
echo "\$*" >> "$SBX/calls"
[ -f "$SBX/stuck" ] && exit 0
case "\$*" in *remount,rw*) echo rw > "$SBX/state" ;; *remount,ro*) echo ro > "$SBX/state" ;; esac
EOF
printf '#!/bin/sh\nexit 0\n' > "$SBX/bin/flock"
printf '#!/bin/sh\necho "$*" >> "%s/logger"\n' "$SBX" > "$SBX/bin/logger"
chmod +x "$SBX/bin/"*

run_writer() {  # $1 = initial state (ro|rw); prints the state after exit, child status in $SBX/rc
    local rc=0
    echo "$1" > "$SBX/state"
    : > "$SBX/calls"
    PATH="$SBX/bin:$PATH" BOOT="$SBX/boot" SNAPMULTI_BOOT_LOCK="$SBX/lock" bash -c '
        source "$1"
        boot_write_lock test || exit 4
        trap boot_write_restore EXIT
        boot_write_rw test || exit 5
        [[ "$(cat "$2")" == rw ]] || exit 3
    ' _ "$HELPER" "$SBX/state" || rc=$?
    echo "$rc" > "$SBX/rc"
    cat "$SBX/state"
}
[[ "$(run_writer ro)" == ro ]] && ok "was ro → back to ro" || ko "was ro → not restored to ro"
[[ "$(cat "$SBX/rc")" == 0 ]] && ok "was ro: writer saw a rw partition" || ko "was ro: writer exited $(cat "$SBX/rc")"
[[ "$(run_writer rw)" == rw ]] && ok "was rw (firstboot) → stays rw" || ko "was rw → remounted ro"
[[ "$(cat "$SBX/rc")" == 0 ]] && ok "was rw: writer saw a rw partition" || ko "was rw: writer exited $(cat "$SBX/rc")"
grep -q 'remount,ro' "$SBX/calls" && ko "rw start still issued remount,ro" || ok "rw start: no remount,ro issued"

touch "$SBX/stuck"
: > "$SBX/logger"
rc=0
echo ro > "$SBX/state"
PATH="$SBX/bin:$PATH" BOOT="$SBX/boot" SNAPMULTI_BOOT_LOCK="$SBX/lock" bash -c '
    source "$1"; boot_write_rw test' _ "$HELPER" || rc=$?
[[ "$rc" == 1 ]] && ok "remount that does not take → rc 1" || ko "stuck remount returned rc $rc"
grep -q 'failed to remount rw' "$SBX/logger" && ok "stuck remount is logged" || ko "stuck remount not logged"

rm -f "$SBX/stuck"
: > "$SBX/state"
: > "$SBX/calls"
: > "$SBX/logger"
rc=0
PATH="$SBX/bin:$PATH" BOOT="$SBX/boot" SNAPMULTI_BOOT_LOCK="$SBX/lock" bash -c '
    source "$1"; boot_write_rw test' _ "$HELPER" || rc=$?
[[ "$rc" == 1 ]] && ok "unreadable mount state → rc 1" || ko "unreadable mount state returned rc $rc"
[[ ! -s "$SBX/calls" ]] && ok "unreadable mount state: no remount issued" || ko "unreadable mount state still remounted"
grep -q 'cannot read the mount state' "$SBX/logger" && ok "unreadable mount state is logged" || ko "unreadable mount state not logged"

# Restore that fails: the partition stays rw and the log says so.
cat > "$SBX/bin/mount" <<MOUNT_STUB
#!/bin/sh
case "\$*" in *remount,rw*) echo rw > "$SBX/state" ;; *remount,ro*) echo "mount: busy" >&2; exit 32 ;; esac
MOUNT_STUB
echo ro > "$SBX/state"
: > "$SBX/logger"
PATH="$SBX/bin:$PATH" BOOT="$SBX/boot" SNAPMULTI_BOOT_LOCK="$SBX/lock" bash -c '
    source "$1"; boot_write_rw test && boot_write_restore' _ "$HELPER" || true
grep -q 'left rw (remount ro failed: mount: busy)' "$SBX/logger" && ok "failed restore is logged" || ko "failed restore not logged"

echo
echo "Results: $pass passed, $fail failed"
exit $(( fail > 0 ? 1 : 0 ))
