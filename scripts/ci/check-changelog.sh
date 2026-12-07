#!/usr/bin/env bash
# Changelog guard: a branch that changes code must also change CHANGELOG.md,
# or say why not in a commit message line:
#
#     Changelog: none (<reason>)
#
# "Code" is every changed file except documentation: *.md (CHANGELOG.md,
# CHANGELOG-ARCHIVE.md, README, ...), docs/** and LICENSE*. Renames are not
# followed: a file moved into docs/ counts as a deletion of the old path, so
# code cannot pass as documentation by being moved. No changed file at all
# passes.
#
# Two modes:
#   work tree (default): the branch commits plus tracked working-tree changes
#       against the merge base with the base ref; for the gate, which checks
#       local work.
#   head ref (--head): only the commits up to <ref>, with CHANGELOG.md read
#       from <ref>; the working tree is ignored, so an uncommitted
#       CHANGELOG.md edit cannot satisfy it. For the pre-push hook (the
#       outgoing commit) and CI (the pull request head).
#
# Usage: scripts/ci/check-changelog.sh [--base <ref>] [--head <ref>]
# Base ref: --base, else $CHANGELOG_BASE_REF, else $GATE_BASE_REF, else
# origin/main, else main. Fails if none of them exists.
# Head ref: --head, else $CHANGELOG_HEAD_REF; without either, work tree mode.
# Bash 3.2 and Bash 5 compatible.

set -euo pipefail

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "ERROR: required tool '$1' not found in PATH" >&2
        exit 1
    fi
}

require_cmd git

base_ref=""
head_ref=""
while [ $# -gt 0 ]; do
    case "$1" in
        --base)
            if [ $# -lt 2 ]; then
                echo "ERROR: --base needs a ref" >&2
                exit 2
            fi
            base_ref="$2"
            shift 2
            ;;
        --head)
            if [ $# -lt 2 ]; then
                echo "ERROR: --head needs a ref" >&2
                exit 2
            fi
            head_ref="$2"
            shift 2
            ;;
        -h | --help)
            sed -n '2,28p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
done

if [ -z "$base_ref" ]; then
    base_ref="${CHANGELOG_BASE_REF:-${GATE_BASE_REF:-}}"
fi
if [ -z "$base_ref" ]; then
    if git rev-parse --verify --quiet "refs/remotes/origin/main^{commit}" >/dev/null; then
        base_ref="origin/main"
    elif git rev-parse --verify --quiet "refs/heads/main^{commit}" >/dev/null; then
        base_ref="main"
    else
        echo "ERROR: no base ref: neither origin/main nor main exists; pass --base <ref>" >&2
        exit 1
    fi
fi
if ! git rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null; then
    echo "ERROR: base ref '$base_ref' does not exist" >&2
    exit 1
fi

if [ -z "$head_ref" ]; then
    head_ref="${CHANGELOG_HEAD_REF:-}"
fi
if [ -n "$head_ref" ]; then
    if ! head_commit="$(git rev-parse --verify --quiet "${head_ref}^{commit}")"; then
        echo "ERROR: head ref '$head_ref' does not exist" >&2
        exit 1
    fi
else
    head_commit="HEAD"
fi

if ! merge_base="$(git merge-base "$base_ref" "$head_commit")"; then
    echo "ERROR: no merge base between '$base_ref' and '${head_ref:-HEAD}' (shallow clone?)" >&2
    exit 1
fi

# --no-renames: a rename is reported as the old and the new path, so a code
# file moved into docs/ still lists its code path.
if [ -n "$head_ref" ]; then
    changed="$(git -c core.quotepath=off diff --no-renames --name-only "$merge_base" "$head_commit")"
else
    changed="$(git -c core.quotepath=off diff --no-renames --name-only "$merge_base")"
fi
if [ -z "$changed" ]; then
    echo "check-changelog: no changes against $base_ref"
    exit 0
fi

# No here-documents or here-strings in this guard. Bash 3.2 writes them to a
# temporary file; when that write fails the input is empty, the loop never
# runs and the guard passes. Pipelines do not have that gap: a failing one
# stops the script under set -e. The loop lives in a function, because bash
# 3.2 misparses a case statement inside $( ).
list_code_files() {
    while IFS= read -r file; do
        case "$file" in
            CHANGELOG.md | CHANGELOG-ARCHIVE.md | *.md | docs/* | LICENSE* | */LICENSE*) ;;
            *) printf '  %s\n' "$file" ;;
        esac
    done
}
code_files="$(printf '%s\n' "$changed" | list_code_files)"
# CHANGELOG.md counts as updated only when it is added or modified (not
# deleted or type-changed) and the diff adds a non-blank line, so deleting or
# emptying it cannot satisfy the guard. awk prints a marker instead of using
# its exit status, and reads the whole diff instead of exiting early: an early
# exit closes the pipe and git dies with SIGPIPE (141) under pipefail, so a
# failing git diff is the only error here.
changelog_added_lines() {
    git -c core.quotepath=off diff --no-renames --diff-filter=AM -U0 "$@" -- CHANGELOG.md |
        awk '/^@@/ { body = 1; next } body && /^\+[[:space:]]*[^[:space:]]/ { found = 1 } END { if (found) print "added" }'
}
if [ -n "$head_ref" ]; then
    changelog_lines="$(changelog_added_lines "$merge_base" "$head_commit")"
else
    changelog_lines="$(changelog_added_lines "$merge_base")"
fi
changelog_changed=0
if [ -n "$changelog_lines" ]; then changelog_changed=1; fi

if [ -z "$code_files" ]; then
    echo "check-changelog: documentation-only change, no entry needed"
    exit 0
fi
if [ "$changelog_changed" -eq 1 ]; then
    echo "check-changelog: CHANGELOG.md updated"
    exit 0
fi

messages="$(git log --format=%B "${merge_base}..${head_commit}")"
opt_out='^[[:space:]]*Changelog:[[:space:]]*none[[:space:]]*\([^)[:space:]][^)]*\)[[:space:]]*$'
# grep exits 1 when no line matches and 2 or more on a real error (bad
# pattern, unreadable input); only the first one means "no trailer".
grep_status=0
justified="$(printf '%s\n' "$messages" | grep -E "$opt_out")" || grep_status=$?
if [ "$grep_status" -ge 2 ]; then
    echo "ERROR: grep failed (exit $grep_status) while reading the commit messages" >&2
    exit 1
fi
if [ -n "$justified" ]; then
    echo "check-changelog: no CHANGELOG.md change, justified by a 'Changelog: none (...)' commit line"
    exit 0
fi

{
    echo "ERROR: code changed against $base_ref but CHANGELOG.md did not:"
    printf '%s\n' "$code_files"
    echo "Add an entry under [Unreleased] in CHANGELOG.md, or put a line like"
    echo "  Changelog: none (<reason>)"
    echo "in a commit message of the branch (the reason must not be empty)."
} >&2
exit 1
