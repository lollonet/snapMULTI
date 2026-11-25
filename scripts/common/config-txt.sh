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
#     is missing. Helpers do not log; callers report the change.
#   - The file is rewritten in place (same inode, same mode).
#
# NB: `set -euo pipefail` intentionally omitted — function library.

# _config_txt_rewrite FILE PREFIX REPLACEMENT — replace PREFIX at the start
# of every line that begins with it; the rest of the line is kept.
_config_txt_rewrite() {
    local file="$1" prefix="$2" replacement="$3" tmp rc
    [[ -f "$file" ]] || return 1
    tmp=$(mktemp) || return 1
    PREFIX="$prefix" REPL="$replacement" awk '
        BEGIN { p = ENVIRON["PREFIX"]; r = ENVIRON["REPL"]; n = 0 }
        index($0, p) == 1 { print r substr($0, length(p) + 1); n++; next }
        { print }
        END { exit (n > 0 ? 0 : 3) }
    ' "$file" > "$tmp"
    rc=$?
    if (( rc == 0 )); then
        cat "$tmp" > "$file" || rc=1
    else
        rc=1
    fi
    rm -f "$tmp"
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
# 0 when the file changed.
config_txt_fix_usb_i2s() {
    local file="$1" changed=1
    if config_txt_disable "$file" "otg_mode=1" "conflicts with I2S HATs"; then
        echo "Disabled otg_mode=1 (conflicts with I2S audio HATs)"
        changed=0
    fi
    if config_txt_replace "$file" "dtoverlay=dwc2,dr_mode=host" "dtoverlay=dwc2"; then
        echo "Removed dr_mode=host from dwc2 overlay (conflicts with I2S HATs)"
        changed=0
    fi
    return "$changed"
}
