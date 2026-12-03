#!/usr/bin/env bash
# boot-write.sh — shared protocol for writing to the boot partition.
#
# The FAT32 boot partition (/boot/firmware, or /boot on older layouts) is
# the only path that survives a reboot under overlayroot. It is normally
# mounted ro; backup-mpd.sh, backup-snapmulti-state.sh and
# save-diagnostics.sh remount it rw to write, from timers that can fire
# in the same second. The protocol:
#
#   1. boot_write_lock TAG — serialise on /run/snapmulti-boot-write.lock
#      (fd 9, 60 s). Without it, one writer's EXIT remount,ro lands in the
#      middle of another's write ("Read-only file system", snapvideo
#      2026-05-29).
#   2. boot_write_rw TAG — remount rw and check it took: mount(8) can
#      return 0 while the fs stays ro.
#   3. boot_write_restore — from the caller's EXIT trap: put the partition
#      back ro only if it was ro before. During firstboot it is rw on
#      purpose (raspi-config, cmdline patches) and must stay rw.
#
# On lock timeout, an unreadable mount state or a failed remount the
# helpers log through `logger -t TAG` and return 1; callers exit 0 so the
# next timer tick retries. An unreadable state is never taken for rw: the
# restore step would then leave a ro partition rw.
#
# Installed by firstboot.sh and deploy.sh to
# /usr/local/lib/snapmulti/boot-write.sh; the writers, installed alone in
# /usr/local/bin, source it from there.
#
# Env: BOOT (default /boot/firmware, else /boot); SNAPMULTI_BOOT_LOCK
# relocates the lock for the test suite.
#
# NB: `set -euo pipefail` intentionally omitted — function library.

if [[ -z "${BOOT:-}" ]]; then
    if [[ -d /boot/firmware ]]; then
        BOOT=/boot/firmware
    else
        BOOT=/boot
    fi
fi
BOOT_WAS_RO=false
_BOOT_WRITE_TAG=boot-write

# Mount options of the filesystem holding $BOOT (-T: also when $BOOT is a
# plain directory, as on a non-Pi host). Empty when findmnt cannot tell.
_boot_mount_opts() {
    findmnt -n -o OPTIONS -T "$BOOT" 2>/dev/null
}

_opts_ro() {
    printf '%s\n' "$1" | tr ',' '\n' | grep -qx ro
}

boot_write_lock() {
    local tag="$1"
    exec 9>"${SNAPMULTI_BOOT_LOCK:-/run/snapmulti-boot-write.lock}"
    if ! flock -w 60 9; then
        logger -t "$tag" "skipped: could not acquire the boot-partition write lock within 60s"
        return 1
    fi
}

boot_write_rw() {
    local tag="$1" opts mount_err
    _BOOT_WRITE_TAG="$tag"
    opts=$(_boot_mount_opts)
    if [[ -z "$opts" ]]; then
        logger -t "$tag" "skipped: cannot read the mount state of $BOOT — next run retries"
        return 1
    fi
    if ! _opts_ro "$opts"; then
        return 0
    fi
    BOOT_WAS_RO=true
    mount_err=$(mount -o remount,rw "$BOOT" 2>&1 || true)
    opts=$(_boot_mount_opts)
    if [[ -z "$opts" ]] || _opts_ro "$opts"; then
        logger -t "$tag" "skipped: $BOOT failed to remount rw (mount err: ${mount_err:-none}) — next run retries"
        return 1
    fi
}

boot_write_restore() {
    local mount_err
    if [[ "$BOOT_WAS_RO" == "true" ]]; then
        if ! mount_err=$(mount -o remount,ro "$BOOT" 2>&1); then
            logger -t "$_BOOT_WRITE_TAG" "warning: $BOOT left rw (remount ro failed: ${mount_err:-no message})"
        fi
    fi
}
