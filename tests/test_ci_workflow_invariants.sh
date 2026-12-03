#!/usr/bin/env bash
# Static and behavioral checks on the scheduled CI workflows:
#   - scan.yml runs on GitHub-hosted runners, and both jobs can read the
#     repo and upload SARIF results
#   - upstream-release-check.yml does not recreate a tracking issue that
#     was closed, matches the exact version, emits tracker state, only
#     closes superseded issues when the replacement tracker is open, and
#     restricts cleanup to the matching upstream prefix
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR/.."
SCAN="$ROOT/.github/workflows/scan.yml"
UPSTREAM="$ROOT/.github/workflows/upstream-release-check.yml"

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

# Body of one job: from "  <id>:" up to the next key at the same indent.
job_block() {
    awk -v id="  $1:" '$0 == id {on=1; next} on && /^  [^ #]/ {exit} on' "$SCAN"
}

# Body of one step: from "- name: <name>" up to the next step.
step_block() {
    awk -v head="      - name: $1" \
        '$0 == head {on=1; next} on && /^      - / {exit} on' "$UPSTREAM"
}

# Extracted run: | shell script for one step (10-space YAML indent stripped).
step_run_body() {
    step_block "$1" | awk '
        /^        run: \|/ {on=1; next}
        on && /^        [^ ]/ {exit}
        on {sub(/^          /, ""); print}
    '
}

echo "## Container scan runs on GitHub-hosted runners"
for job in scan scan-upstream; do
    # shellcheck disable=SC2034  # read inside assert eval
    block=$(job_block "$job")
    assert "grep -qE '^    runs-on: ubuntu-latest$' <<< \"\$block\"" "$job: runs-on ubuntu-latest"
    assert "grep -qE '^      contents: read$' <<< \"\$block\"" "$job: contents: read"
    assert "grep -qE '^      security-events: write$' <<< \"\$block\"" "$job: security-events: write"
done
assert "! grep -q 'snapcast-runner' '$SCAN'" "no snapcast-runner left in scan.yml"

echo
echo "## Upstream issue de-duplication & cleanup (static)"
# shellcheck disable=SC2034  # read inside assert eval
lookup=$(step_block "Look up existing tracking issue for this version")
# shellcheck disable=SC2034  # read inside assert eval
close=$(step_block "Close superseded tracking issues for this upstream")
assert "[[ -n \"\$lookup\" ]]" "lookup step found"
assert "[[ -n \"\$close\" ]]" "close step found"
assert "grep -qE -- '--state all' <<< \"\$lookup\"" "lookup searches open and closed issues"
assert "! grep -qE -- '--state open' <<< \"\$lookup\"" "lookup is not limited to open issues"
assert "grep -qF 'title_prefix=\"[upstream] \${NAME} \${LATEST} \"' <<< \"\$lookup\"" \
    "lookup builds the exact version prefix"
assert "grep -qF 'startswith(\$prefix)' <<< \"\$lookup\"" "lookup filters titles on that prefix"
assert "grep -qF 'echo \"state=\${existing_state}\"' <<< \"\$lookup\"" \
    "lookup emits tracker state"

assert "grep -qF \"if: steps.resolve.outputs.stale == 'true' && (steps.create.outputs.number != '' || steps.existing.outputs.state == 'OPEN')\" <<< \"\$close\"" \
    "close step runs only when a new or open tracker exists"
assert "grep -qF 'upstream_prefix=\"[upstream] \${NAME} \"' <<< \"\$close\"" \
    "close step builds the exact upstream prefix"

# The numeric guard must come before the jq filter that uses CURRENT_NUM.
# shellcheck disable=SC2034  # read inside assert eval
guard_line=$({ grep -nF '[[ "${CURRENT_NUM}" =~ ^[0-9]+$ ]] || exit 0' <<< "$close" || true; } | head -1 | cut -d: -f1)
# shellcheck disable=SC2034  # read inside assert eval
jq_line=$({ grep -nF 'select((.title | startswith($prefix)) and (.number != $current))' <<< "$close" || true; } | head -1 | cut -d: -f1)
assert "[[ -n \"\$guard_line\" && -n \"\$jq_line\" ]] && (( guard_line < jq_line ))" \
    "CURRENT_NUM is validated before jq runs"
assert "grep -qF -- '--argjson current \"\$CURRENT_NUM\"' <<< \"\$close\"" \
    "CURRENT_NUM is passed safely via jq --argjson"

echo
echo "## Upstream issue de-duplication & cleanup (behavioral)"
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

mkdir -p "$tmpdir/bin"
cat > "$tmpdir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_CALL_LOG"
case "${1:-} ${2:-}" in
    "issue list")
        cat "$GH_STUB_FILE"
        ;;
    "issue close")
        printf '%s\n' "${3:-}" >> "$GH_CLOSE_LOG"
        ;;
    *)
        echo "unexpected gh invocation: $*" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$tmpdir/bin/gh"

lookup_script="$tmpdir/lookup.sh"
close_script="$tmpdir/close.sh"
step_run_body "Look up existing tracking issue for this version" > "$lookup_script"
step_run_body "Close superseded tracking issues for this upstream" > "$close_script"
assert "[[ -s \"\$lookup_script\" && -s \"\$close_script\" ]]" \
    "extracted lookup and close scripts from workflow"

run_lookup_case() {
    local name="$1" latest="$2" json="$3" out_file="$4"
    printf '%s\n' "$json" > "$tmpdir/stub.json"
    : > "$out_file"
    : > "$tmpdir/calls.log"
    : > "$tmpdir/closes.log"
    PATH="$tmpdir/bin:$PATH" \
        GH_STUB_FILE="$tmpdir/stub.json" \
        GH_CALL_LOG="$tmpdir/calls.log" \
        GH_CLOSE_LOG="$tmpdir/closes.log" \
        GITHUB_OUTPUT="$out_file" \
        GH_TOKEN="stub" \
        NAME="$name" \
        LATEST="$latest" \
        bash "$lookup_script" >/dev/null
}

# 1. Closed-only current tracker (#754, CLOSED) -> num=754, state=CLOSED
out_closed="$tmpdir/out_closed"
run_lookup_case "shairport-sync" "5.6.3" \
    '[{"number":754,"title":"[upstream] shairport-sync 5.6.3 available (pinned alpine-apk)","state":"CLOSED"}]' \
    "$out_closed"
# shellcheck disable=SC2034  # read inside assert eval
closed_output=$(cat "$out_closed")
assert "grep -qx 'num=754' <<< \"\$closed_output\" && grep -qx 'state=CLOSED' <<< \"\$closed_output\"" \
    "closed-only current tracker emits num=754 and state=CLOSED"

# 2. Open + closed match for same version (#7 CLOSED, #9 OPEN) -> num=9, state=OPEN
out_both="$tmpdir/out_both"
run_lookup_case "shairport-sync" "5.6.3" \
    '[{"number":7,"title":"[upstream] shairport-sync 5.6.3 available (pinned alpine-apk)","state":"CLOSED"},{"number":9,"title":"[upstream] shairport-sync 5.6.3 available (pinned alpine-apk)","state":"OPEN"}]' \
    "$out_both"
# shellcheck disable=SC2034  # read inside assert eval
both_output=$(cat "$out_both")
assert "grep -qx 'num=9' <<< \"\$both_output\" && grep -qx 'state=OPEN' <<< \"\$both_output\"" \
    "lookup prefers OPEN over CLOSED when both exist"

# 3. Version prefix boundary: 5.6 must not match 5.6.2
out_boundary="$tmpdir/out_boundary"
run_lookup_case "shairport-sync" "5.6" \
    '[{"number":741,"title":"[upstream] shairport-sync 5.6.2 available (pinned alpine-apk)","state":"OPEN"}]' \
    "$out_boundary"
# shellcheck disable=SC2034  # read inside assert eval
boundary_output=$(cat "$out_boundary")
assert "grep -qx 'num=' <<< \"\$boundary_output\" && grep -qx 'state=' <<< \"\$boundary_output\"" \
    "lookup enforces trailing space on version prefix (5.6 != 5.6.2)"

# 4. Cleanup unrelated-title & prefix-trap protection
printf '%s\n' '[
  {"number":754,"title":"[upstream] shairport-sync 5.6.3 available (pinned alpine-apk)"},
  {"number":741,"title":"[upstream] shairport-sync 5.6.2 available (pinned alpine-apk)"},
  {"number":800,"title":"[upstream] other-tool mentions shairport-sync 5.6.2"},
  {"number":801,"title":"[upstream] shairport-sync-ng 1.0 available (pinned 0.9)"}
]' > "$tmpdir/close_stub.json"
: > "$tmpdir/calls.log"
: > "$tmpdir/closes.log"
PATH="$tmpdir/bin:$PATH" \
    GH_STUB_FILE="$tmpdir/close_stub.json" \
    GH_CALL_LOG="$tmpdir/calls.log" \
    GH_CLOSE_LOG="$tmpdir/closes.log" \
    GH_TOKEN="stub" \
    NAME="shairport-sync" \
    LATEST="5.6.3" \
    CURRENT_NUM="754" \
    bash "$close_script" >/dev/null
# shellcheck disable=SC2034  # read inside assert eval
closed_nums=$(tr '\n' ' ' < "$tmpdir/closes.log" | sed 's/ *$//')
assert "[[ \"\$closed_nums\" == '741' ]]" \
    "close script closes only matching upstream older issue (got: '$closed_nums')"

# 5. Cleanup non-numeric CURRENT_NUM exits 0 and never invokes gh
: > "$tmpdir/calls.log"
: > "$tmpdir/closes.log"
PATH="$tmpdir/bin:$PATH" \
    GH_STUB_FILE="$tmpdir/close_stub.json" \
    GH_CALL_LOG="$tmpdir/calls.log" \
    GH_CLOSE_LOG="$tmpdir/closes.log" \
    GH_TOKEN="stub" \
    NAME="shairport-sync" \
    LATEST="5.6.3" \
    CURRENT_NUM="" \
    bash "$close_script" >/dev/null
# shellcheck disable=SC2034  # read inside assert eval
empty_calls=$(cat "$tmpdir/calls.log")
assert "[[ -z \"\$empty_calls\" ]]" \
    "non-numeric CURRENT_NUM exits 0 without calling gh"

echo
echo "## Summary"
echo "  Passed: $pass"
echo "  Failed: $fail"
[[ $fail -eq 0 ]]
