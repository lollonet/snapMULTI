#!/usr/bin/env bash
# config-txt.sh — single owner of line edits to the Pi's config.txt.
#
# Used on the host by prepare-sd.sh (the SD card's config.txt) and on the
# Pi by client setup.sh / setup-zero2w.sh (/boot/firmware/config.txt).
# Pure bash + awk (no `sed -i`), so it behaves the same on macOS, Linux
# and the Pi.
#
# Contract:
#   - Idempotent: a line that was already edited no longer matches.
#   - Return 0 when the file changed, 1 when nothing matched or the file
#     is missing, 2 when the write failed. Helpers do not log; callers
#     report the change.
#   - The new content is written to a temp file next to FILE and renamed
#     over it, so a failed write (full or read-only partition) leaves
#     FILE as it was. Mode and owner are kept where the filesystem has
#     them.
#
# NB: `set -euo pipefail` intentionally omitted — function library.

# _config_txt_rewrite FILE PREFIX REPLACEMENT — replace PREFIX at the start
# of every line that begins with it; the rest of the line is kept.
_config_txt_rewrite() {
    local file="$1" prefix="$2" replacement="$3" tmp rc
    [[ -f "$file" ]] || return 1
    tmp=$(mktemp "$file.XXXXXX" 2>/dev/null) || return 2
    # cp -p gives the temp file FILE's mode and owner; FAT has neither, and
    # there a plain copy is enough.
    if cp -p "$file" "$tmp" 2>/dev/null || cp "$file" "$tmp" 2>/dev/null; then
        rc=0
        PREFIX="$prefix" REPL="$replacement" awk '
            BEGIN { p = ENVIRON["PREFIX"]; r = ENVIRON["REPL"]; n = 0 }
            index($0, p) == 1 { print r substr($0, length(p) + 1); n++; next }
            { print }
            END { exit (n > 0 ? 0 : 3) }
        ' "$file" > "$tmp" || rc=$?
    else
        rc=2
    fi
    case "$rc" in
        0) mv -f "$tmp" "$file" 2>/dev/null || rc=2 ;;
        3) rc=1 ;;
        *) rc=2 ;;
    esac
    (( rc == 0 )) || rm -f "$tmp"
    return "$rc"
}

# config_txt_disable FILE SETTING REASON — comment out every line that
# starts with SETTING: `#SETTING # disabled by snapMULTI (REASON)`.
config_txt_disable() {
    _config_txt_rewrite "$1" "$2" "#$2 # disabled by snapMULTI ($3)"
}

# config_txt_replace FILE OLD_PREFIX NEW_PREFIX — rewrite the start of
# every line that begins with OLD_PREFIX.
config_txt_replace() {
    _config_txt_rewrite "$1" "$2" "$3"
}

# config_txt_fix_usb_i2s FILE — undo the Imager defaults that force USB
# into host mode (`otg_mode=1`, `dtoverlay=dwc2,dr_mode=host`); both
# break GPIO I2S/I2C to audio HATs. Echoes one line per change; returns
# 0 when the file changed, 1 when it was already clean, 2 when either
# write failed (a change that did land is still echoed).
config_txt_fix_usb_i2s() {
    local file="$1" changed=1 failed=0 rc
    rc=0; config_txt_disable "$file" "otg_mode=1" "conflicts with I2S HATs" || rc=$?
    if (( rc == 0 )); then
        echo "Disabled otg_mode=1 (conflicts with I2S audio HATs)"
        changed=0
    elif (( rc == 2 )); then
        failed=1
    fi
    rc=0; config_txt_replace "$file" "dtoverlay=dwc2,dr_mode=host" "dtoverlay=dwc2" || rc=$?
    if (( rc == 0 )); then
        echo "Removed dr_mode=host from dwc2 overlay (conflicts with I2S HATs)"
        changed=0
    elif (( rc == 2 )); then
        failed=1
    fi
    (( failed == 0 )) || return 2
    return "$changed"
}
