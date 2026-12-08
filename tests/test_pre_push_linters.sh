#!/usr/bin/env bash
# Tests for scripts/git-hooks/pre-push linter pinning: the hook must read
# the ruff/hadolint/shellcheck pins from validate.yml, run a local binary
# only when it matches the pin, fall back to uvx / Docker for the pinned
# version, skip when neither exists, and exit non-zero when the pins are
# missing. An installed ShellCheck of another version with no pinned runner
# fails the push instead of being skipped. The changelog guard checks the
# pushed commits, never the working tree.
# Bash 3.2 + bash 5 compatible.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOK="$ROOT/scripts/git-hooks/pre-push"
WORKFLOW="$ROOT/.github/workflows/validate.yml"

pass=0
fail=0

check() {
    local desc="$1"
    shift
    if "$@"; then
        echo "  PASS: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc"
        fail=$((fail + 1))
    fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# PATH holds only the tools the hook needs plus per-case stubs, so a real
# ruff / uvx / docker / hadolint on the host never leaks into a case.
TOOLS="$TMP/tools"
mkdir -p "$TOOLS"
for t in sed head awk; do
    ln -s "$(command -v "$t")" "$TOOLS/$t"
done

stub() {
    # stub <dir> <name> <version output> [exit code]
    mkdir -p "$1"
    printf '#!/bin/sh\necho "%s"\nexit %s\n' "$3" "${4:-0}" > "$1/$2"
    chmod +x "$1/$2"
}

docker_stub() {
    # docker_stub <dir> <exit code of `docker info`>; `docker run` logs its args
    mkdir -p "$1"
    cat > "$1/docker" <<EOF
#!/bin/sh
case "\$1" in
    info) exit $2 ;;
    run)  printf '%s\n' "\$@" > "$1/docker.args" ;;
esac
EOF
    chmod +x "$1/docker"
}

linters() {
    # linters <stub dir> <cwd> -> --print-linters output
    (cd "$2" && PATH="$1:$TOOLS" "$BASH" "$HOOK" --print-linters)
}

field() {
    # field <output> <key>
    printf '%s\n' "$1" | sed -n "s/^$2=//p"
}

echo "Pins come from validate.yml"
out=$(linters "$TMP/none" "$ROOT")
ruff_pin=$(field "$out" ruff_pin)
hl_pin=$(field "$out" hadolint_pin)
check "ruff pin is set" test -n "$ruff_pin"
check "hadolint pin is set" test -n "$hl_pin"
check "validate.yml installs ruff==$ruff_pin" grep -qF "pip install ruff==$ruff_pin" "$WORKFLOW"
check "validate.yml installs hadolint v$hl_pin" grep -qF "HL_VERSION=\"v$hl_pin\"" "$WORKFLOW"

echo "ruff resolution"
stub "$TMP/r1" ruff "ruff $ruff_pin"
check "matching local ruff is used" test "$(field "$(linters "$TMP/r1" "$ROOT")" ruff_cmd)" = "ruff"
stub "$TMP/r2" ruff "ruff 99.0.0"
stub "$TMP/r2" uvx "ruff $ruff_pin"
check "mismatched ruff falls back to uvx pin" \
    test "$(field "$(linters "$TMP/r2" "$ROOT")" ruff_cmd)" = "uvx ruff@$ruff_pin"
stub "$TMP/r3" ruff "ruff 99.0.0"
check "mismatched ruff without uvx is skipped" test -z "$(field "$(linters "$TMP/r3" "$ROOT")" ruff_cmd)"
stub "$TMP/r4" ruff "ruff 99.0.0"
stub "$TMP/r4" uvx "error: failed to fetch ruff" 2
check "uvx that cannot fetch the pin is skipped, not run" \
    test -z "$(field "$(linters "$TMP/r4" "$ROOT")" ruff_cmd)"

echo "hadolint resolution"
stub "$TMP/h1" hadolint "Haskell Dockerfile Linter $hl_pin"
check "matching local hadolint is used" \
    test "$(field "$(linters "$TMP/h1" "$ROOT")" hadolint_cmd)" = "hadolint"
stub "$TMP/h5" hadolint "Haskell Dockerfile Linter v$hl_pin-no-git"
check "matching local hadolint with v prefix / -suffix is used" \
    test "$(field "$(linters "$TMP/h5" "$ROOT")" hadolint_cmd)" = "hadolint"
stub "$TMP/h2" hadolint "Haskell Dockerfile Linter 99.0.0"
docker_stub "$TMP/h2" 0
h2=$(field "$(linters "$TMP/h2" "$ROOT")" hadolint_cmd)
check "mismatched hadolint falls back to pinned image" \
    test "${h2#*hadolint/hadolint:v$hl_pin }" = "hadolint"
mkdir -p "$TMP/repo with space"
(cd "$TMP/repo with space" && PATH="$TMP/h2:$TOOLS" eval "$h2 --config .hadolint.yaml Dockerfile.x")
check "the Docker command evals with the cwd mounted as one argument" \
    grep -qxF "$TMP/repo with space:/w" "$TMP/h2/docker.args"
stub "$TMP/h3" hadolint "Haskell Dockerfile Linter 99.0.0"
check "mismatched hadolint without docker is skipped" \
    test -z "$(field "$(linters "$TMP/h3" "$ROOT")" hadolint_cmd)"
stub "$TMP/h4" hadolint "Haskell Dockerfile Linter 99.0.0"
docker_stub "$TMP/h4" 1
check "docker CLI with the daemon down is skipped, not run" \
    test -z "$(field "$(linters "$TMP/h4" "$ROOT")" hadolint_cmd)"

echo "shellcheck resolution"
sc_pin=$(field "$out" shellcheck_pin)
check "shellcheck pin is set" test -n "$sc_pin"
check "validate.yml installs shellcheck v$sc_pin" grep -qF "SC_VERSION=\"v$sc_pin\"" "$WORKFLOW"
stub "$TMP/s1" shellcheck "version: $sc_pin"
check "matching local shellcheck is used" \
    test "$(field "$(linters "$TMP/s1" "$ROOT")" shellcheck_cmd)" = "shellcheck"
stub "$TMP/s2" shellcheck "version: 99.0.0"
docker_stub "$TMP/s2" 0
s2=$(field "$(linters "$TMP/s2" "$ROOT")" shellcheck_cmd)
check "mismatched shellcheck falls back to the pinned image" \
    test "${s2#*koalaman/shellcheck:v$sc_pin}" = ""
(cd "$TMP/repo with space" && PATH="$TMP/s2:$TOOLS" eval "$s2 -x -S warning a.sh")
check "the shellcheck Docker command mounts the cwd as one argument" \
    grep -qxF "$TMP/repo with space:/w" "$TMP/s2/docker.args"
check "... and passes the shellcheck arguments to the image" \
    grep -qxF "warning" "$TMP/s2/docker.args"
stub "$TMP/s3" shellcheck "version: 99.0.0"
check "mismatched shellcheck without docker has no runner" \
    test -z "$(field "$(linters "$TMP/s3" "$ROOT")" shellcheck_cmd)"
stub "$TMP/s4" shellcheck "version: 99.0.0"
docker_stub "$TMP/s4" 1
check "docker CLI with the daemon down has no shellcheck runner" \
    test -z "$(field "$(linters "$TMP/s4" "$ROOT")" shellcheck_cmd)"
docker_stub "$TMP/s5" 0
s5=$(field "$(linters "$TMP/s5" "$ROOT")" shellcheck_cmd)
check "no local shellcheck falls back to the pinned image" \
    test "${s5#*koalaman/shellcheck:v$sc_pin}" = ""
check "... and it is a Docker command" test "${s5#docker run }" != "$s5"

echo "Hook lints the same Dockerfiles as validate.yml"
check "client Dockerfiles are in the hook's hadolint loop" \
    grep -qF 'client/common/docker/*/Dockerfile' "$HOOK"

echo "Missing pins fail hard"
mkdir -p "$TMP/nopins/.github/workflows"
echo "jobs: {}" > "$TMP/nopins/.github/workflows/validate.yml"
rc=0
err=$(cd "$TMP/nopins" && PATH="$TOOLS" "$BASH" "$HOOK" --print-linters 2>&1 >/dev/null) || rc=$?
check "workflow without pins exits non-zero" test "$rc" -ne 0
check "... saying it cannot read the pins" grep -q 'cannot read ruff/hadolint/shellcheck pins' <<< "$err"
mkdir -p "$TMP/noworkflow"
rc=0
err=$(cd "$TMP/noworkflow" && PATH="$TOOLS" "$BASH" "$HOOK" --print-linters 2>&1 >/dev/null) || rc=$?
check "missing workflow exits non-zero" test "$rc" -ne 0
check "... saying validate.yml is not found" grep -q 'validate.yml not found' <<< "$err"

# The whole hook in a throwaway repository, with stub tools only. Its checks
# that need a tool the PATH lacks (ruff, pytest, hadolint) are skipped.
FULL="$TMP/full-tools"
mkdir -p "$FULL"
for t in sed head awk bash git sort cat; do
    ln -s "$(command -v "$t")" "$FULL/$t"
done
PYTHON_EXE=$(python3 -c 'import sys; print(sys.executable)')
ln -s "$PYTHON_EXE" "$FULL/python3"

REPO="$TMP/pushrepo"
ZERO=0000000000000000000000000000000000000000

repo_git() {
    env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
        git -C "$REPO" -c commit.gpgsign=false "$@"
}

mkdir -p "$REPO/.github/workflows" "$REPO/scripts/ci" "$REPO/scripts/git-hooks"
cp "$WORKFLOW" "$REPO/.github/workflows/validate.yml"
cp "$ROOT/scripts/ci/check-changelog.sh" "$ROOT/scripts/ci/check-docs.sh" \
    "$ROOT/scripts/ci/check_docs.py" "$REPO/scripts/ci/"
cp "$HOOK" "$REPO/scripts/git-hooks/pre-push"
printf '# Changelog\n' > "$REPO/CHANGELOG.md"
printf '# Readme\n' > "$REPO/README.md"
printf '# Leggimi\n' > "$REPO/README.it.md"
printf 'echo 1\n' > "$REPO/scripts/app.sh"
repo_git init -q
repo_git symbolic-ref HEAD refs/heads/main
repo_git add -A
repo_git commit -q -m base
repo_git checkout -q -b with-entry
printf 'echo 2\n' > "$REPO/scripts/app.sh"
printf '# Changelog\n- entry\n' > "$REPO/CHANGELOG.md"
repo_git commit -q -am "code and entry"
WITH_ENTRY=$(repo_git rev-parse HEAD)
repo_git checkout -q main
repo_git checkout -q -b no-entry
printf 'echo 3\n' > "$REPO/scripts/app.sh"
repo_git commit -q -am "code only"
NO_ENTRY=$(repo_git rev-parse HEAD)

run_hook() {
    # run_hook <stub dir> <stdin text|-> -> sets OUT and RC
    RC=0
    if [ "$2" = "-" ]; then
        OUT=$(cd "$REPO" && PATH="$1:$FULL" "$BASH" scripts/git-hooks/pre-push </dev/null 2>&1) || RC=$?
    else
        OUT=$(cd "$REPO" && printf '%s\n' "$2" | PATH="$1:$FULL" "$BASH" scripts/git-hooks/pre-push 2>&1) || RC=$?
    fi
}
push_line() {
    # push_line <local sha> [remote ref]
    echo "refs/heads/x $1 ${2:-refs/heads/x} $ZERO"
}

echo "ShellCheck of another version fails the hook"
repo_git checkout -q with-entry
stub "$TMP/f1" shellcheck "version: 99.0.0"
run_hook "$TMP/f1" "$(push_line "$WITH_ENTRY")"
check "installed shellcheck off the pin, no Docker: hook fails" test "$RC" -eq 1
check "... says which version it found and what CI pins" \
    grep -qF "shellcheck 99.0.0 is installed, CI pins $sc_pin" <<< "$OUT"
check "... counts it as a failed check, not a pass" grep -qF "1 check(s) failed" <<< "$OUT"
check "... and never prints the success line" test -z "$(grep -F 'All checks passed' <<< "$OUT" || true)"
stub "$TMP/f2" shellcheck "version: 99.0.0"
docker_stub "$TMP/f2" 1
run_hook "$TMP/f2" "$(push_line "$WITH_ENTRY")"
check "installed shellcheck off the pin, Docker daemon down: hook fails" test "$RC" -eq 1
stub "$TMP/f3" shellcheck "version: 99.0.0"
docker_stub "$TMP/f3" 0
run_hook "$TMP/f3" "$(push_line "$WITH_ENTRY")"
check "installed shellcheck off the pin, Docker up: hook passes via the image" test "$RC" -eq 0
check "... which ran the pinned koalaman/shellcheck image" \
    grep -qxF "koalaman/shellcheck:v$sc_pin" "$TMP/f3/docker.args"
stub "$TMP/f4" shellcheck "version: $sc_pin"
run_hook "$TMP/f4" "$(push_line "$WITH_ENTRY")"
check "shellcheck on the pin: hook passes" test "$RC" -eq 0
run_hook "$TMP/none" "$(push_line "$WITH_ENTRY")"
check "no shellcheck at all, no Docker: skipped with a warning, hook passes" test "$RC" -eq 0
check "... and the warning names shellcheck" grep -qF "shellcheck $sc_pin unavailable" <<< "$OUT"

echo "Changelog guard judges the pushed commits, not the working tree"
repo_git checkout -q no-entry
printf '# Changelog\n- uncommitted entry\n' > "$REPO/CHANGELOG.md"
run_hook "$TMP/none" "$(push_line "$NO_ENTRY")"
check "pushing code without an entry fails although CHANGELOG.md is edited, uncommitted" \
    test "$RC" -eq 1
check "... in the changelog guard" grep -qF "Changelog guard ($NO_ENTRY)" <<< "$OUT"
run_hook "$TMP/none" "-"
check "run by hand (no ref lines) it checks HEAD, also ignoring the edit" test "$RC" -eq 1
repo_git checkout -q -- CHANGELOG.md
repo_git checkout -q with-entry
run_hook "$TMP/none" "$(push_line "$NO_ENTRY")"
check "the pushed sha is checked, not the checked-out branch" test "$RC" -eq 1
run_hook "$TMP/none" "$(push_line "$WITH_ENTRY")"
check "pushing the commit that carries the entry passes" test "$RC" -eq 0
run_hook "$TMP/none" "$(push_line "$ZERO")"
check "a ref deletion pushes no commits: guard skipped, hook passes" test "$RC" -eq 0
check "... saying so" grep -qF "no branch commits pushed" <<< "$OUT"
run_hook "$TMP/none" "$(push_line "$NO_ENTRY" refs/tags/v1)"
check "a tag push is not branch work: guard skipped" test "$RC" -eq 0
run_hook "$TMP/none" "$(push_line "$WITH_ENTRY"; push_line "$NO_ENTRY")"
check "one bad ref among several fails the push" test "$RC" -eq 1

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
