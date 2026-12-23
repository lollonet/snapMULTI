#!/bin/sh
set -eu

state=/var/lib/mympd/state
mkdir -p "$state"
if [ ! -s "$state/home_list" ]; then
    tmp=$(mktemp "$state/.home_list.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    cp /etc/snapmulti/mympd-home.jsonl "$tmp"
    mv "$tmp" "$state/home_list"
    trap - EXIT
fi
exec /usr/bin/mympd "$@"
