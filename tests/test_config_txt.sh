#!/usr/bin/env bash
# scripts/common/config-txt.sh — config.txt line edits shared by
# prepare-sd.sh, client setup.sh and setup-zero2w.sh:
#
# - config_txt_disable comments out lines starting with a setting, keeps
#   the rest of the line, and is idempotent (rc 1 on the second run)
# - config_txt_replace rewrites a line prefix only
# - config_txt_fix_usb_i2s undoes the Imager USB host-mode defaults and
#   reports each change
# - a missing file is rc 1, not an error; the mode is kept
# - a failed write is rc 2 and leaves the file and its directory as they were

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../scripts/common/config-txt.sh
source "$SCRIPT_DIR/../scripts/common/config-txt.sh"

pass=0
fail=0
ok() { echo "  PASS: $1"; pass=$((pass + 1)); }
ko() { echo "  FAIL: $1"; fail=$((fail + 1)); }
assert_eq() {
    if [[ "$1" == "$2" ]]; then ok "$3"; else ko "$3 (got '$1', expected '$2')"; fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
CFG="$TMP/config.txt"

echo "=== config_txt_disable ==="
printf 'dtparam=audio=on\n[all]\ndtparam=audio=on # tail\n#dtparam=audio=on\n' > "$CFG"
rc=0; config_txt_disable "$CFG" "dtparam=audio=on" "HAT installed" || rc=$?
assert_eq "$rc" "0" "rc 0 when lines changed"
assert_eq "$(sed -n 1p "$CFG")" "#dtparam=audio=on # disabled by snapMULTI (HAT installed)" "line commented with reason"
assert_eq "$(sed -n 3p "$CFG")" "#dtparam=audio=on # disabled by snapMULTI (HAT installed) # tail" "rest of the line kept"
assert_eq "$(sed -n 4p "$CFG")" "#dtparam=audio=on" "already-commented line untouched"
rc=0; config_txt_disable "$CFG" "dtparam=audio=on" "HAT installed" || rc=$?
assert_eq "$rc" "1" "second run: nothing to change (rc 1)"

echo
echo "=== config_txt_replace ==="
printf 'dtoverlay=dwc2,dr_mode=host\ndtoverlay=dwc2\n' > "$CFG"
rc=0; config_txt_replace "$CFG" "dtoverlay=dwc2,dr_mode=host" "dtoverlay=dwc2" || rc=$?
assert_eq "$rc" "0" "rc 0 when the prefix matched"
assert_eq "$(cat "$CFG")" "$(printf 'dtoverlay=dwc2\ndtoverlay=dwc2')" "prefix rewritten, other lines kept"

echo
echo "=== config_txt_fix_usb_i2s ==="
printf 'otg_mode=1\ndtoverlay=dwc2,dr_mode=host\narm_64bit=1\n' > "$CFG"
chmod 640 "$CFG"
msgs=$(config_txt_fix_usb_i2s "$CFG") && rc=0 || rc=$?
assert_eq "$rc" "0" "rc 0 when the file changed"
assert_eq "$(printf '%s\n' "$msgs" | wc -l | tr -d ' ')" "2" "one message per change"
assert_eq "$(sed -n 1p "$CFG")" "#otg_mode=1 # disabled by snapMULTI (conflicts with I2S HATs)" "otg_mode=1 disabled"
assert_eq "$(sed -n 2p "$CFG")" "dtoverlay=dwc2" "dr_mode=host removed, dwc2 kept"
assert_eq "$(sed -n 3p "$CFG")" "arm_64bit=1" "unrelated line kept"
assert_eq "$(ls -l "$CFG" | cut -c1-10)" "-rw-r-----" "mode kept"
msgs=$(config_txt_fix_usb_i2s "$CFG") && rc=0 || rc=$?
assert_eq "$rc" "1" "second run: rc 1"
assert_eq "$msgs" "" "second run: no messages"

echo
echo "=== missing file ==="
rc=0; config_txt_disable "$TMP/none.txt" "otg_mode=1" "x" || rc=$?
assert_eq "$rc" "1" "missing file → rc 1"
[[ ! -e "$TMP/none.txt" ]] && ok "missing file not created" || ko "missing file was created"

echo
echo "=== unguarded call under set -e ==="
printf 'hdmi_group=2\n' > "$CFG"
rc=0
bash -euc 'source "$1"; config_txt_disable "$2" "otg_mode=1" "x"' _ \
    "$SCRIPT_DIR/../scripts/common/config-txt.sh" "$CFG" || rc=$?
assert_eq "$rc" "1" "no match → rc 1, not the awk status"
assert_eq "$(ls "$TMP" | wc -l | tr -d ' ')" "1" "no match: no temp file left behind"

echo
echo "=== failed write ==="
printf 'otg_mode=1\ndtoverlay=dwc2,dr_mode=host\n' > "$CFG"
before=$(cat "$CFG")
mv() { return 1; }
rc=0; config_txt_disable "$CFG" "otg_mode=1" "x" || rc=$?
assert_eq "$rc" "2" "failed rename → rc 2"
msgs=$(config_txt_fix_usb_i2s "$CFG") && rc=0 || rc=$?
assert_eq "$rc" "2" "config_txt_fix_usb_i2s reports a failed write (rc 2)"
assert_eq "$msgs" "" "no change announced when nothing was written"
unset -f mv
assert_eq "$(cat "$CFG")" "$before" "file content untouched"
assert_eq "$(ls "$TMP" | wc -l | tr -d ' ')" "1" "no temp file left behind"

# Full partition: awk writes part of the content, then fails.
awk() { printf 'partial'; return 2; }
rc=0; config_txt_disable "$CFG" "otg_mode=1" "x" || rc=$?
unset -f awk
assert_eq "$rc" "2" "failed content write → rc 2"
assert_eq "$(cat "$CFG")" "$before" "partial content never replaces the file"
assert_eq "$(ls "$TMP" | wc -l | tr -d ' ')" "1" "no temp file left behind"

echo
echo "Results: $pass passed, $fail failed"
exit $(( fail > 0 ? 1 : 0 ))
