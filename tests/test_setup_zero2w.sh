#!/usr/bin/env bash
# Static + invocation checks for client/common/scripts/setup-zero2w.sh.
#
# What this test guarantees:
#   1. Script exists, executable, shellcheck-clean, bash-syntax-valid.
#   2. snapclient install uses distro apt (Trixie 0.31, Bookworm 0.27)
#      — not the badaix .deb release (Bookworm-only, fails on Trixie).
#   3. The systemd drop-in path uses the canonical .service.d/ pattern
#      and declares restart limits.
#   4. The script exits non-zero on snapclient install failure so
#      firstboot.sh records the failure, and tells the operator how to
#      recover (nothing re-runs firstboot automatically).
#   5. --help invocation returns 0 (script is callable without root).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETUP="$SCRIPT_DIR/../client/common/scripts/setup-zero2w.sh"

pass=0
fail=0

assert() {
    local cond="$1" desc="$2"
    if eval "$cond"; then
        echo "  PASS: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc"
        fail=$((fail + 1))
    fi
}

echo "== client/common/scripts/setup-zero2w.sh =="

# 1. File present + executable + syntactic
assert "[[ -f \"$SETUP\" ]]" "file present"
assert "[[ -x \"$SETUP\" ]]" "file executable"
assert "bash -n \"$SETUP\"" "bash -n passes"
if command -v shellcheck >/dev/null 2>&1; then
    assert "shellcheck \"$SETUP\"" "shellcheck clean"
fi
assert 'grep -qE "^set -euo pipefail" "$SETUP"' \
    "uses set -euo pipefail"

# 2. snapclient install source: distro apt, not badaix .deb URL
assert 'grep -qE "apt-get install .* snapclient" "$SETUP"' \
    "installs snapclient from distro apt"
assert '! grep -qE "github\\.com/badaix/snapcast/releases" "$SETUP"' \
    "no badaix .deb URL (would fail on Trixie — libflac12 unresolvable)"
assert '! grep -qE "^[[:space:]]*sha256sum |^SNAPCLIENT_SHA256_" "$SETUP"' \
    "no SHA256 pinning (apt handles signatures)"

# 3. Pre-install version-installed short-circuit
assert 'grep -qF "dpkg-query -W -f" "$SETUP"' \
    "idempotent: short-circuits when snapclient package already installed"

# 4. systemd drop-in path canonical + restart limits present
assert 'grep -qF "/etc/systemd/system/snapclient.service.d" "$SETUP"' \
    "drop-in path uses /etc/systemd/system/snapclient.service.d/"
for k in "StartLimitBurst=5" "StartLimitIntervalSec=300" "Restart=on-failure"; do
    assert "grep -qF \"$k\" \"$SETUP\"" \
        "drop-in declares $k"
done

# 5. Exit 1 on install failure, with accurate recovery advice. Nothing
#    re-runs firstboot by itself (cloud-init runcmd runs once); the operator
#    re-runs firstboot.sh (resumes from the last completed step) or reflashes.
assert '! grep -qF "retry on next boot" "$SETUP"' \
    "no false 'retry on next boot' promise"
assert 'grep -qF "sudo bash /boot/firmware/snapmulti/firstboot.sh" "$SETUP"' \
    "install failure names the manual firstboot.sh re-run"
exit_lines=$(grep -cE "^[[:space:]]+exit 1" "$SETUP" || true)
assert "[[ \"$exit_lines\" -ge 1 ]]" \
    "has >= 1 'exit 1' bailout site — got $exit_lines"

# 6. --help works without root + does not invoke apt
help_out=$(bash "$SETUP" --help 2>&1 || true)
assert 'echo "$help_out" | grep -qi "usage"' \
    "--help prints usage and exits 0"
assert '[[ "$help_out" != *"apt-get install -y --no-install-recommends snapclient"* ]]' \
    "--help path does not invoke apt-get install snapclient"

# 7. Audio HAT detection wiring
assert 'grep -qE "command -v detect_hat" "$SETUP"' \
    "calls detect_hat (not the nonexistent detect_audio_hat)"
assert 'grep -qE "resolve_hat_config_name" "$SETUP"' \
    "normalises HAT_CONFIG via resolve_hat_config_name"
assert 'grep -qF "audio-hats" "$SETUP"' \
    "loads HAT_CARD_NAME / HAT_OVERLAY from audio-hats/*.conf"

# 7a. detect_hat must NOT be called in $(...) command substitution.
# Subshell scope discards HAT_DETECTION_SOURCE side-effect, so the
# downstream log reads "source: none" even on a successful detection.
# Use tempfile capture (same pattern as setup.sh:279-285) to preserve
# the global. Observed live on pi-zero before this fix.
assert '! grep -qE "_hat_config=\\\$\\(detect_hat" "$SETUP"' \
    "detect_hat NOT called in command substitution (would lose HAT_DETECTION_SOURCE)"
assert 'grep -qE "mktemp.*snapclient-hat" "$SETUP"' \
    "detect_hat output captured via mktemp tempfile (preserves global side-effects)"

# 8. config.txt write: dtoverlay line must have NO inline comment
#    (bootloader treats anything after `=` as part of the value).
assert 'awk '\''/echo "dtoverlay=\$HAT_OVERLAY"/'\'' "$SETUP" | grep -vqE "#"' \
    "dtoverlay line emitted to config.txt has no trailing inline comment"
assert 'grep -qF "dtparam=i2s=on" "$SETUP"' \
    "config.txt block enables I2S bus (dtparam=i2s=on)"
assert 'grep -qF "dtparam=audio=off" "$SETUP"' \
    "config.txt block disables on-board HDMI audio (dtparam=audio=off)"
assert 'grep -qE "SNAPCLIENT ZERO2W AUDIO HAT START" "$SETUP"' \
    "config.txt edits are wrapped in a marker block (idempotent)"
# Run the script's own config.txt block: the factory line must be
# commented out, before the marker block that adds audio=off.
cfg_block=$(sed -n '/^        MARKER_START=/,/^        ok "Audio HAT overlay block written/p' "$SETUP")
BOOT_CONFIG="$(mktemp)"
printf 'arm_64bit=1\ndtparam=audio=on\nhdmi_force_hotplug=1\n' > "$BOOT_CONFIG"
(
    # shellcheck source=../scripts/common/config-txt.sh
    source "$SCRIPT_DIR/../scripts/common/config-txt.sh"
    ok() { :; }
    HAT_NAME="Test HAT"
    HAT_OVERLAY="hifiberry-dac"
    eval "$cfg_block"
)
cfg_after=$(cat "$BOOT_CONFIG")
rm -f "$BOOT_CONFIG"
assert '[[ "$(sed -n 1p <<<"$cfg_after")" == "arm_64bit=1" && "$(sed -n 2p <<<"$cfg_after")" == "#dtparam=audio=on # disabled"* && "$(sed -n 3p <<<"$cfg_after")" == "hdmi_force_hotplug=1" ]]' \
    "factory dtparam=audio=on is commented out (config_txt_disable) before adding audio=off"
assert '[[ "$(grep -c "^dtparam=audio=" <<<"$cfg_after")" == 1 && "$(grep -n "^dtparam=audio=off$" <<<"$cfg_after" | cut -d: -f1)" -gt 3 ]]' \
    "only dtparam=audio=off stays active, appended after the original lines"
assert '[[ "$(tail -4 <<<"$cfg_after" | head -3 | tr "\n" ";")" == "dtparam=i2s=on;dtoverlay=hifiberry-dac;dtparam=audio=off;" ]]' \
    "marker block carries i2s, the overlay and audio=off in that order"

# 9. /etc/asound.conf write referencing HAT_CARD_NAME
assert 'grep -qE "/etc/asound\\.conf" "$SETUP"' \
    "writes /etc/asound.conf"
assert 'grep -qE "hw:CARD=\\\$HAT_CARD_NAME" "$SETUP"' \
    "asound.conf slave.pcm points to hw:CARD=\$HAT_CARD_NAME"

echo
echo "Results: $pass passed, $fail failed"
exit $(( fail > 0 ? 1 : 0 ))
