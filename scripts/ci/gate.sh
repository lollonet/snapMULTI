#!/usr/bin/env bash
# Single local quality gate: the checks CI runs, in order, stopping at the
# first failure. A missing tool is an error, never a skip, and so is a tool
# whose version differs from the CI pin in validate.yml (shellcheck, hadolint,
# ruff, Python).
#
#   1. docker compose config   (offline, --env-file /dev/null: no env file read)
#   2. shellcheck              (same file sets as validate.yml)
#   3. hadolint                (server + client Dockerfiles)
#   4. ruff check + format     (Python paths of CONTROL.yaml)
#   5. pytest                  (tests/ and client/tests/)
#   6. scripts/ci/check-changelog.sh   (base ref: $GATE_BASE_REF, optional)
#   7. scripts/ci/check-docs.sh
#
# Usage: scripts/ci/gate.sh        (from anywhere; runs at the repo root)
# Not covered on purpose: Python typecheck (mypy/pyright) and Bash formatting
# (shfmt) are not used by this project; there are no generated documents to
# verify. The bash test suites run in CI only (validate.yml).
# Bash 3.2 (macOS /bin/bash) and Bash 5 compatible.

set -euo pipefail

CURRENT_STEP="preflight"
on_exit() {
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "gate: FAILED at step: $CURRENT_STEP" >&2
    fi
}
trap on_exit EXIT

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "ERROR: required tool '$1' not found in PATH" >&2
        exit 1
    fi
}

gate_step() {
    CURRENT_STEP="$1"
    echo "==> $1"
}

src="${BASH_SOURCE[0]}"
case "$src" in
    */*) here="${src%/*}" ;;
    *) here="." ;;
esac
ROOT="$(cd "$here/../.." && pwd)"

for tool in git docker shellcheck hadolint ruff pytest python3; do
    require_cmd "$tool"
done
if ! docker compose version >/dev/null 2>&1; then
    echo "ERROR: required tool 'docker compose' (Compose v2 plugin) not found" >&2
    exit 1
fi

cd "$ROOT"

# The CI pins live in validate.yml, the only place they are set. A linter of
# another version reports other findings, so a mismatch stops the gate here
# rather than giving a local result that CI will not reproduce.
ci_pin() {
    sed -nE "$1" "$ROOT/.github/workflows/validate.yml" | head -n 1
}
require_pin() { # <tool> <version found> <version pinned in validate.yml>
    if [ -z "$3" ]; then
        echo "ERROR: cannot read the $1 pin from .github/workflows/validate.yml" >&2
        exit 1
    fi
    if [ "$2" != "$3" ]; then
        echo "ERROR: $1 $2 found, CI pins $3 (.github/workflows/validate.yml)" >&2
        echo "Put $1 $3 first in PATH; the gate does not run other versions." >&2
        exit 1
    fi
    echo "$1 $2 (CI pin)"
}
require_pin shellcheck "$(shellcheck --version | sed -n 's/^version: //p')" \
    "$(ci_pin 's/.*SC_VERSION="v?([0-9][0-9.]*)".*/\1/p')"
require_pin hadolint "$(hadolint --version | sed 's/^.* //')" \
    "$(ci_pin 's/.*HL_VERSION="v?([0-9][0-9.]*)".*/\1/p')"
require_pin ruff "$(ruff --version | awk '{print $2}')" \
    "$(ci_pin 's/.*pip install ruff==([0-9][0-9.]*).*/\1/p')"
require_pin python "$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')" \
    "$(ci_pin "s/.*python-version: '([0-9][0-9.]*)'.*/\\1/p")"

# Every ${VAR} in docker-compose.yml has a default and the file has no
# env_file/include, so an empty env file is the whole contract: the gate reads
# no project or service env file. (An explicit --env-file also stops Compose
# from loading ./.env.)
gate_step "docker compose config (offline, no env file)"
docker compose --env-file /dev/null config --quiet

gate_step "shellcheck"
SC_FILES=()
for f in scripts/*.sh scripts/*/*.sh client/common/scripts/*.sh client/tests/*.sh; do
    if [ -f "$f" ]; then SC_FILES+=("$f"); fi
done
SC_TESTS=()
for f in tests/test_*.sh; do
    if [ -f "$f" ]; then SC_TESTS+=("$f"); fi
done
if [ "${#SC_FILES[@]}" -eq 0 ] || [ "${#SC_TESTS[@]}" -eq 0 ]; then
    echo "ERROR: no shell scripts found to check (wrong directory?)" >&2
    exit 1
fi
shellcheck -x -S warning "${SC_FILES[@]}"
# SC2034 (unused variable) is off for the tests: the eval-inside-assert
# pattern uses variables the linter cannot trace (see validate.yml).
shellcheck -x -S warning -e SC2034 "${SC_TESTS[@]}"

gate_step "hadolint"
DOCKERFILES=()
for f in Dockerfile.* client/common/docker/*/Dockerfile; do
    if [ -f "$f" ]; then DOCKERFILES+=("$f"); fi
done
if [ "${#DOCKERFILES[@]}" -eq 0 ]; then
    echo "ERROR: no Dockerfiles found to check (wrong directory?)" >&2
    exit 1
fi
hadolint --config .hadolint.yaml --failure-threshold warning "${DOCKERFILES[@]}"

gate_step "ruff check"
ruff check docker/metadata-service/ scripts/meta_*.py scripts/ci/ tests/
gate_step "ruff format --check"
ruff format --check docker/metadata-service/ scripts/meta_*.py scripts/ci/ tests/

gate_step "pytest tests/"
pytest tests/ -q --tb=short
if [ -d client/tests ]; then
    gate_step "pytest client/tests/"
    pytest client/tests/ -q --tb=short
fi

gate_step "changelog guard"
if [ -n "${GATE_BASE_REF:-}" ]; then
    "$BASH" scripts/ci/check-changelog.sh --base "$GATE_BASE_REF"
else
    "$BASH" scripts/ci/check-changelog.sh
fi

gate_step "docs check"
"$BASH" scripts/ci/check-docs.sh

CURRENT_STEP="done"
echo "gate: all checks passed"
