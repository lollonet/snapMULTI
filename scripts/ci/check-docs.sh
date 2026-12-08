#!/usr/bin/env bash
# Documentation check: relative links, cited repo paths and EN/IT parity.
# The checks live in check_docs.py next to this script (stdlib only); see its
# docstring for the exact rules and for why there are no generated documents
# to verify.
#
# Usage: scripts/ci/check-docs.sh [--root <dir>]
#   --root <dir>  repository root to check (default: this repository); lets
#                 the tests run against a throwaway tree, offline.
# Bash 3.2 and Bash 5 compatible.

set -euo pipefail

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "ERROR: required tool '$1' not found in PATH" >&2
        exit 1
    fi
}

src="${BASH_SOURCE[0]}"
case "$src" in
    */*) here="${src%/*}" ;;
    *) here="." ;;
esac
here="$(cd "$here" && pwd)"
root="$(cd "$here/../.." && pwd)"

while [ $# -gt 0 ]; do
    case "$1" in
        --root)
            if [ $# -lt 2 ]; then
                echo "ERROR: --root needs a directory" >&2
                exit 2
            fi
            root="$2"
            shift 2
            ;;
        -h | --help)
            sed -n '2,12p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
done

require_cmd python3
exec python3 "$here/check_docs.py" "$root"
