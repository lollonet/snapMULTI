#!/usr/bin/env bash
# Sourced as a function library; `set -euo pipefail` intentionally omitted
# to avoid altering the calling shell's error mode. Every error path below
# is covered with explicit `if !` guards.
#
# overlayroot-lifecycle.sh — SSOT for overlayroot enable/disable persistence.
#
# Sourced by:
#   - scripts/common/system-tune.sh   (server + client firstboot finalize)
#   - client/common/scripts/ro-mode.sh (on-device operator CLI)
#
# Depends on cmdline_ensure_overlayroot / cmdline_remove_overlayroot from
# scripts/common/cmdline-manager.sh — the caller is responsible for sourcing
# cmdline-manager.sh first (both system-tune.sh and ro-mode.sh already do).
#
# Logging: prefers ok/warn/info from unified-log.sh when present; falls back to
# echo so the file is usable in the bare ro-mode CLI context.

if ! declare -F ok    >/dev/null 2>&1; then ok()   { echo "[OK]   $*";   }; fi
if ! declare -F warn  >/dev/null 2>&1; then warn() { echo "[WARN] $*" >&2; }; fi
if ! declare -F info  >/dev/null 2>&1; then info() { echo "[INFO] $*";   }; fi

# Write the cmdline.txt token and /etc/overlayroot.local.conf that activate
# overlayroot=tmpfs:recurse=0 on next boot. recurse=0 overlays only `/`,
# leaving NFS/USB fstab entries writable (avoids systemd ordering cycles).
persist_overlayroot_enabled() {
    if ! cmdline_ensure_overlayroot; then
        warn "overlayroot: failed to patch cmdline.txt (missing file or sed failed)"
        return 1
    fi

    if ! cat > /etc/overlayroot.local.conf <<'OREOF'
overlayroot="tmpfs:recurse=0"
overlayroot_cfgdisk="disabled"
OREOF
    then
        warn "overlayroot: failed to write /etc/overlayroot.local.conf"
        return 1
    fi

    ok "overlayroot persisted for next boot"
}

# Reverse of persist_overlayroot_enabled. `root_prefix` lets the caller point
# at a non-default rootfs (e.g. /media/root-ro when disabling from inside the
# active overlay — ro-mode.sh disable uses this to clear the lower layer too).
persist_overlayroot_disabled() {
    local root_prefix="${1:-}"

    if ! cmdline_remove_overlayroot; then
        warn "overlayroot: failed to unpatch cmdline.txt (missing file or sed failed)"
        return 1
    fi

    rm -f "${root_prefix}/etc/overlayroot.local.conf"

    if [[ -z "$root_prefix" ]]; then
        ok "overlayroot disabled for next boot"
    fi
}

# Remove the overlayroot activation files from the lower root of a live
# overlay. overlayroot reads <lower>/etc/overlayroot.local.conf at boot even
# when cmdline.txt has no overlayroot= token, so a copy left there keeps
# tmpfs mode on. The lower layer is mounted ro while the overlay is active:
# remount it rw for the removal. Returns 1 when the file survives.
clear_lower_overlayroot() {
    local lower="${1:-/media/root-ro}"
    local conf="$lower/etc/overlayroot.local.conf"
    local opts was_ro=false

    [[ -d "$lower/etc" ]] || return 0

    opts=$(findmnt -rno OPTIONS "$lower" 2>/dev/null || true)
    if [[ ",$opts," == *,ro,* ]]; then
        if ! mount -o remount,rw "$lower"; then
            warn "overlayroot: cannot remount $lower read-write"
            return 1
        fi
        was_ro=true
    fi

    rm -f "$conf" "$lower/etc/systemd/system.conf.d/overlayfs-workaround.conf"
    sync
    # EBUSY is expected while the overlay is live; the reboot drops the mount.
    if [[ "$was_ro" == true ]]; then
        mount -o remount,ro "$lower" 2>/dev/null || true
    fi

    if [[ -e "$conf" ]]; then
        warn "overlayroot: $conf is still present, read-only mode would stay on after reboot"
        return 1
    fi
}

# Install /etc/initramfs-tools/hooks/snapmulti-lzma so the next
# update-initramfs bundles liblzma.so.5 into the generated image. Required
# because kmod inside initramfs is linked against liblzma and needs it to
# decompress .ko.xz modules — without it, `modprobe -qb overlay` fails with
# "xz: can't load and resolve symbols" and init-bottom/overlayroot falls
# back to ext4 on next boot. Observed live on snapdigi 2026-06-01.
#
# Call sequence — see PR #592:
#   1. install_initramfs_lzma_hook  (this function — installs the hook)
#   2. raspi-config nonint do_overlayfs 0  (caller — internally runs
#      `update-initramfs -c -k all` which picks up the hook on its first
#      pass; this is the ONLY initramfs rebuild on this path)
#   3. persist_overlayroot_enabled  (caller — writes cmdline.txt + the
#      /etc/overlayroot.local.conf tmpfs marker)
#
# Reorder the call BEFORE raspi-config — running it after means the
# hook only matters on the SECOND rebuild round, which is exactly what
# `ensure_overlayroot_initramfs_ready` used to do and which broke under
# /boot/firmware ro at finalize time (PR #586 / #592 historical).
#
# The hook file itself lives in scripts/common/initramfs-hooks/snapmulti-lzma
# (shipped to both /opt/snapmulti/ and /opt/snapclient/ via prepare-sd.sh).
# Caller passes the source path; missing-source is a non-fatal warning so an
# operator running ro-mode on an older install doesn't get hard-blocked.
install_initramfs_lzma_hook() {
    local hook_src="${1:-}"
    local hook_dst="/etc/initramfs-tools/hooks/snapmulti-lzma"

    if [[ -z "$hook_src" ]]; then
        warn "overlayroot: no initramfs lzma hook source provided — skipping"
        return 0
    fi
    if [[ ! -f "$hook_src" ]]; then
        warn "overlayroot: initramfs lzma hook source missing at $hook_src"
        return 0
    fi

    # Defensive: the hook directory is created by the initramfs-tools
    # package on every supported snapMULTI target (Pi OS bookworm /
    # trixie), but a stripped staging or a minimal container image may
    # not have it. `install -m 755` would fail with "No such file or
    # directory" in that case; `mkdir -p` is a no-op when the dir
    # already exists.
    mkdir -p "$(dirname "$hook_dst")" 2>/dev/null || true

    install -m 755 "$hook_src" "$hook_dst" || {
        warn "overlayroot: failed to install $hook_dst"
        return 1
    }
    ok "overlayroot: initramfs lzma hook installed ($hook_dst)"
}

# Refresh modules.dep for every installed kernel. Standalone from any
# update-initramfs run because depmod ONLY writes under /lib/modules
# (rootfs / overlayroot upper layer) — there is no /boot/firmware ro
# collision and the cost is ~50 ms per kernel.
#
# Why this exists: snapdigi was observed on 2026-06-01 with a stale
# 204-byte modules.dep on the next-boot kernel (apt full-upgrade had
# installed it during firstboot but raspi-config's `update-initramfs
# -c -k all` had run with the truncated artefact). The pre-PR helper
# `ensure_overlayroot_initramfs_ready` did TWO jobs — depmod + a
# second-pass update-initramfs — and only the second job collided with
# /boot/firmware ro. Keeping just the depmod loop preserves the safety
# net without re-introducing the rebuild round.
#
# Returns the worst exit-code seen (0 on full success, non-zero if
# any depmod call failed). Callers warn but do not abort — a missing
# modules.dep is recoverable on next reboot.
refresh_overlayroot_modules_dep() {
    if ! command -v depmod >/dev/null 2>&1; then
        warn "overlayroot: depmod not found — skipping modules.dep refresh"
        return 0
    fi

    local log_target="${UNIFIED_LOG:-/dev/null}"
    local kver_dir kver any_failed=0 any_attempted=0
    for kver_dir in /lib/modules/*; do
        [[ -d "$kver_dir" ]] || continue
        kver="${kver_dir##*/}"
        any_attempted=1
        if ! depmod -a "$kver" >> "$log_target" 2>&1; then
            warn "overlayroot: depmod -a $kver failed (see $log_target)"
            any_failed=1
        fi
    done

    if (( any_attempted == 0 )); then
        warn "overlayroot: no kernel directories found under /lib/modules — modules.dep not refreshed"
        return 1
    fi

    if (( any_failed == 0 )); then
        ok "overlayroot: modules.dep refreshed for every installed kernel"
    fi
    return "$any_failed"
}

# ensure_overlayroot_initramfs_ready was dropped after PR #592. The function
# ran AFTER `raspi-config nonint do_overlayfs 0` to (1) refresh modules.dep
# per kver and (2) re-run `update-initramfs -u -k all` so the snapmulti-lzma
# hook (installed in the prior step) would actually land in /boot/firmware/
# initramfs*. This was load-bearing because the hook was installed AFTER
# raspi-config's own internal `update-initramfs -c -k all`. The second
# rebuild then collided with /boot/firmware being remounted ro by the
# read-only setup step, producing the cosmetic `cp: cannot create regular
# file '/boot/firmware/initramfs8': Read-only file system` warnings that
# claude-review surfaced as the overlay-may-not-activate failure mode.
#
# PR #592 reorders the install flow so install_initramfs_lzma_hook runs
# BEFORE raspi-config. raspi-config's own update-initramfs then picks up
# the hook on its first pass — liblzma lands in initramfs without a second
# rebuild round, the rc-out-of-subshell pipefail bug fixed in PR #586
# becomes moot, and /boot/firmware ro at finalize is harmless because the
# only update-initramfs call already happened while it was rw.
#
# Removed alongside this function: `_initramfs_target_for_kver`,
# `_initramfs_already_has_liblzma`. They existed only to drive the
# idempotency skip in this function and have no other callers.
