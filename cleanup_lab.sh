#!/usr/bin/env bash
set -euo pipefail
(( EUID == 0 )) || { echo "Run with sudo" >&2; exit 1; }
state=/run/wg-nft-lab
exec 9>/run/wg-nft-lab.lock
flock -x 9
[[ -d $state ]] || exit 0
for ns in server client hub; do
    [[ -f $state/$ns.id && -e /run/netns/$ns ]] || continue
    [[ $(stat -Lc '%d:%i' "/run/netns/$ns") == "$(cat "$state/$ns.id")" ]] || { echo "$ns was replaced; inspect manually" >&2; exit 1; }
    mapfile -t pids < <(ip netns pids "$ns")
    if (( ${#pids[@]} )); then kill "${pids[@]}" || true; fi
    ip netns del "$ns"
done
rm -r -- "$state"
