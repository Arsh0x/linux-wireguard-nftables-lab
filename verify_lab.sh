#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
state=/run/wg-nft-lab
ns() { ip netns exec "$@"; }
http() { ns client curl --noproxy '*' -fsS --max-time "$1" -o /dev/null -w 'HTTP %{http_code} bytes=%{size_download} seconds=%{time_total}\n' "http://10.10.0.3:$2/${3:-}"; }
blocked() {
    local rc=0
    http 2 "$1" || rc=$?
    [[ $rc == 28 ]] || { echo "Expected timeout, got curl exit $rc" >&2; return 1; }
}
exec 9>/run/wg-nft-lab.lock
flock -x 9
for nsname in client hub server; do
    [[ $(stat -Lc '%d:%i' "/run/netns/$nsname") == "$(cat "$state/$nsname.id")" ]]
done
logflag=$(sysctl -n net.netfilter.nf_log_all_netns)
capture_pids=()
loss_added=0
restore() {
    set +e
    for pid in "${capture_pids[@]}"; do kill -TERM "$pid" 2>/dev/null; wait "$pid"; done
    if (( loss_added )); then ns server tc qdisc del dev to-hub root; fi
    ns hub nft -f hub_fw.nft
    if [[ $logflag == 0 ]]; then sysctl -qw net.netfilter.nf_log_all_netns=0; fi
}
trap restore EXIT
trap 'exit 130' INT TERM
# The kernel otherwise suppresses nft log messages from noninitial namespaces.
if [[ $logflag == 0 ]]; then sysctl -qw net.netfilter.nf_log_all_netns=1; fi
start=$(date '+%Y-%m-%d %H:%M:%S')
http 5 8080
blocked 9090
ns hub wg show
ip -n client route get 10.10.0.3
ip -n hub route get 10.10.0.3 from 10.10.0.2 iif wg0
ns hub nft -a list ruleset
capture() {
    ip netns exec "$1" tcpdump -Z root -U -nn -s 96 -i wg0 -w "$state/$2.pcap" "$3" 2>"$state/$2.stderr" &
    capture_pids+=("$!")
    for i in {1..50}; do
        if grep -q 'listening on' "$state/$2.stderr"; then return; fi
        sleep .1
    done
    cat "$state/$2.stderr" >&2
    return 1
}
stop_capture() {
    for pid in "${capture_pids[@]}"; do kill -TERM "$pid"; wait "$pid"; done
    capture_pids=()
}
handle=$(ns hub nft -a list chain inet lab forward | awk '/tcp dport 8080/ {print $NF}')
ns hub nft delete rule inet lab forward handle "$handle"
capture hub hub-break 'tcp dst port 8080'
capture server server-break 'tcp dst port 8080'
blocked 8080
stop_capture
ns hub wg show wg0 latest-handshakes
ns hub nft list chain inet lab forward
for scope in hub server; do tcpdump -nn -r "$state/$scope-break.pcap"; done
journalctl -k --since "$start" --grep='HUB-FWD-DROP: ' --no-pager || true
ns hub nft -f hub_fw.nft
http 5 8080
http 30 8080 test.bin
capture server loss 'tcp src port 8080'
ns server tc qdisc add dev to-hub root netem loss 1%
loss_added=1
http 90 8080 test.bin
ns server tc -s qdisc show dev to-hub
stop_capture
tcpdump -nn -S -r "$state/loss.pcap" 2>/dev/null | awk '/seq [0-9]+:[0-9]+/ {for(i=1;i<=NF;i++) if($i=="seq" && ++seen[$(i+1)]==2 && count++<3) print "Repeated sequence range:",$0}'
