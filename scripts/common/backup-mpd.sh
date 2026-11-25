#!/usr/bin/env bash
# Backup MPD database to the boot partition (FAT32, the only path that
# survives a reboot under overlayroot=tmpfs).
# Runs periodically via snapmulti-backup.timer.
#
# Runtime state (snapserver server.json + myMPD state/) is handled by
# backup-snapmulti-state.sh and snapmulti-state-backup.path so it is
# not coupled to MPD availability.
set -euo pipefail

# Client-only hosts have no MPD — nothing to back up.
INSTALL_DIR="${INSTALL_DIR:-/opt/snapmulti}"
[[ -d "$INSTALL_DIR" ]] || exit 0

# Boot-partition write protocol (lock, remount rw, restore). Installed in
# /usr/local/lib/snapmulti; next to this script in the source tree.
_boot_write_lib=/usr/local/lib/snapmulti/boot-write.sh
[[ -f "$_boot_write_lib" ]] || _boot_write_lib="$(dirname "${BASH_SOURCE[0]}")/boot-write.sh"
# shellcheck source=boot-write.sh
source "$_boot_write_lib"

BACKUP_DIR="$BOOT/snapmulti-backup"
BACKUP_DB="$BACKUP_DIR/mpd/data/mpd.db"

# Same gate as restore-snapmulti-state.sh: a truncated or partial copy
# must never replace a good backup (mpd.conf sets compress "yes").
mpd_db_valid() {
    [[ -s "$1" ]] || return 1
    (( $(wc -c < "$1") >= 256 )) || return 1
    gzip -t "$1" 2>/dev/null
}

# On every exit: drop the temp copy taken from the container, and put the
# boot partition back to ro if this run remounted it rw.
MPD_DB=""
container_copy=""
cleanup() {
    [[ -n "$container_copy" ]] && rm -f "$container_copy"
    boot_write_restore
}
trap cleanup EXIT

# Get MPD database path from container.
# Only `running` is safe: `restarting` / `created` / `exited` may have an
# inconsistent or empty mpd.db that would clobber a good prior backup.
container_state=$(docker inspect -f '{{.State.Status}}' mpd 2>/dev/null || echo "absent")
if [[ "$container_state" == "running" ]]; then
    # Copy from running container (most up-to-date). Retry once on transient
    # failure (mid-restart, fsync race) before falling back to host path.
    container_copy=$(mktemp)
    MPD_DB="$container_copy"
    cp_ok=false
    for _ in 1 2; do
        if docker cp mpd:/data/mpd.db "$MPD_DB" 2>/dev/null; then
            cp_ok=true
            break
        fi
        sleep 2
    done
    # Reject a failed or damaged copy — overwriting a good backup with a
    # partial file is worse than skipping.
    if [[ "$cp_ok" != "true" ]] || ! mpd_db_valid "$MPD_DB"; then
        MPD_DB=""
    fi
fi

# Fallback: check host path
if [[ -z "$MPD_DB" ]] && mpd_db_valid "$INSTALL_DIR/mpd/data/mpd.db"; then
    MPD_DB="$INSTALL_DIR/mpd/data/mpd.db"
fi

# Nothing to back up — log it so the timer's next run is observable.
if [[ -z "$MPD_DB" ]]; then
    logger -t backup-mpd "skipped: no usable mpd.db (container_state=$container_state)"
    exit 0
fi

boot_write_lock backup-mpd || exit 0

# Unchanged since the last run (the usual daily case): no remount, no FAT write.
if cmp -s "$MPD_DB" "$BACKUP_DB"; then
    logger -t backup-mpd "skipped: mpd.db unchanged since the last backup"
    exit 0
fi

boot_write_rw backup-mpd || exit 0

mkdir -p "$BACKUP_DIR/mpd/data"
# Leftovers of runs killed mid-copy (other PIDs).
rm -f "$BACKUP_DB".tmp.*

# Stage, flush, then rename: a power cut mid-copy leaves the previous
# backup in place instead of a truncated mpd.db that restore would reject.
tmp_db="$BACKUP_DB.tmp.$$"
cp "$MPD_DB" "$tmp_db"
sync "$tmp_db"
mv "$tmp_db" "$BACKUP_DB"
sync "$BACKUP_DIR/mpd/data"

logger -t backup-mpd "MPD database backed up to $BACKUP_DIR"
