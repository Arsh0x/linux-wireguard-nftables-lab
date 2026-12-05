#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
(( EUID == 0 )) || { echo "Run with sudo" >&2; exit 1; }
umask 077
state=/run/wg-nft-lab
exec 9>/run/wg-nft-lab.lock
flock -x 9
mkdir "$state" || { echo "Inspect existing lab or run cleanup first" >&2; exit 1; }
# Roll back only namespaces successfully created by this run.
trap 'rc=$?; if (( rc )); then flock -u 9; ./cleanup_lab.sh; fi' EXIT
for ns in client hub server; do
    ip netns add "$ns"
    stat -Lc '%d:%i' "/run/netns/$ns" > "$state/$ns.id"
    ip -n "$ns" link set lo up
    ip -n "$ns" link add wg0 type wireguard
    wg genkey > "$state/$ns.key"
    wg pubkey < "$state/$ns.key" > "$state/$ns.pub"
done
for spec in "client 100 2" "server 200 3"; do
    read -r ns subnet overlay <<< "$spec"
    ip -n hub link add "to-$ns" type veth peer name to-hub netns "$ns"
    ip -n hub addr add "192.168.$subnet.1/24" dev "to-$ns"
    ip -n "$ns" addr add "192.168.$subnet.2/24" dev to-hub
    ip -n hub link set "to-$ns" up
    ip -n "$ns" link set to-hub up
    ip -n "$ns" addr add "10.10.0.$overlay/24" dev wg0
    ip netns exec "$ns" wg set wg0 private-key "$state/$ns.key" peer "$(cat "$state/hub.pub")" allowed-ips 10.10.0.0/24 endpoint "192.168.$subnet.1:51820" persistent-keepalive 5
    ip netns exec hub wg set wg0 peer "$(cat "$state/$ns.pub")" allowed-ips "10.10.0.$overlay/32"
done
ip -n hub addr add 10.10.0.1/24 dev wg0
ip netns exec hub wg set wg0 private-key "$state/hub.key" listen-port 51820
ip netns exec hub nft -f hub_fw.nft
ip netns exec hub sysctl -qw net.ipv4.ip_forward=1
for ns in hub client server; do ip -n "$ns" link set wg0 mtu 1420 up; done
mkdir "$state/www"
echo 'application ready' > "$state/www/index.html"
truncate -s 4M "$state/www/test.bin"
for port in 8080 9090; do
    ip netns exec server python3 -m http.server "$port" --bind 10.10.0.3 --directory "$state/www" > "$state/http-$port.log" 2>&1 9>&- &
    for i in {1..50}; do
        if ip netns exec server curl 2>/dev/null --noproxy '*' -fsS -o /dev/null "http://10.10.0.3:$port/"; then break; fi
        sleep .1
    done
    ip netns exec server curl --noproxy '*' -fsS -o /dev/null "http://10.10.0.3:$port/"
done
