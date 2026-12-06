# Linux WireGuard & nftables Firewall Troubleshooting Lab

**Ticket:** The VPN tunnel is up. Why can't the client reach the application?

A fresh TCP connection needs a forwarding decision after the hub decrypts the packet. Removing one allow rule reproduces the outage while both WireGuard peers remain configured and reachable.

```text
                  client               hub                  server
Overlay wg0       10.10.0.2/24 ------ 10.10.0.1/24 ------- 10.10.0.3/24
                                      forward               HTTP 8080, 9090
Underlay veth     to-hub ---- to-client    to-server ---- to-hub
192.168.100.0/24     .2           .1
192.168.200.0/24                                .1           .2
```

Each spoke sends overlay traffic to the hub's UDP port 51820. On the hub, each peer owns a distinct overlay /32. A forwarded packet enters and leaves the same wg0 interface, crossing two separate encrypted links.

## Reproduce on Fedora

Use a Linux kernel with network namespaces, WireGuard, nftables and sch_netem. The three namespace names must be available. Tested on Fedora 45 under WSL2.

```bash
rpm -q wireguard-tools nftables iproute tcpdump iproute-tc
# If tools are missing
sudo dnf install wireguard-tools nftables iproute tcpdump iproute-tc python3 curl
sudo ./setup_lab.sh
sudo ./verify_lab.sh
sudo ./cleanup_lab.sh
```

Setup starts both listeners and checks each locally. Keys are generated with umask 077 under /run/wg-nft-lab, outside Git and the HTTP document root. Verification temporarily enables the host's nf_log_all_netns setting so namespace drops reach the kernel journal. It restores the original setting, packet-loss configuration and baseline policy on exit. Cleanup removes the lab namespaces, keys and captures.

## Follow the ticket

1. **Check tunnel and routes.** Run `sudo ip netns exec hub wg show` for peer endpoints and handshake age. Run `sudo ip -n client route get 10.10.0.3` and `sudo ip -n hub route get 10.10.0.3 from 10.10.0.2 iif wg0`. Both lookups should select wg0.
2. **Establish controls.** From client, curl each server port. Setup already checked both listeners inside server. A working 8080 request confirms the full return path. A 9090 timeout exercises the deny rule.
3. **Reproduce.** The verification script lists the hub chain with handles and deletes the rule matching TCP destination port 8080. Each curl opens a fresh connection. An existing session could still match the established-state rule.
4. **Locate the drop.** Compare `sudo ip netns exec hub nft -a list ruleset` before and during the outage. The allow rule disappears and the final counter increments on each SYN. Inspect `sudo journalctl -k -g 'HUB-FWD-DROP: '` for the source, destination, interfaces and port. Simultaneous wg0 captures show how far the SYN traveled.
5. **Restore service.** Run `sudo ip netns exec hub nft -f hub_fw.nft` to reload the lab table. The verifier does this before retrying the application and running the loss test.

## Expected and observed

| Test | Expected | Observed in one run |
|---|---|---|
| Baseline 8080 | HTTP 200 | 200, 18 bytes |
| Baseline 9090 | Timeout and kernel drop log | curl exit 28, two SYN drops with DPT=9090 |
| Remove 8080 allow | Handshakes persist, new connection fails | Two SYNs at hub, zero at server, drop counter increased from 2 to 4 |
| Restore rule | Fresh request succeeds | HTTP 200 |
| Download 4 MiB | Same byte count with and without loss | 4,194,304 bytes each, 0.0246 s baseline and 0.0670 s with loss |

### Annotated hub capture

Selected fields from tcpdump on hub wg0 during the outage:

```text
00:14:45.882862 IP 10.10.0.2.56446 > 10.10.0.3.8080: Flags [S], seq 2483689177
00:14:46.896914 IP 10.10.0.2.56446 > 10.10.0.3.8080: Flags [S], seq 2483689177
```

The same source port and initial sequence number identify a retry about one second later. The server capture was empty. The matching journal record contained `HUB-FWD-DROP: IN=wg0 OUT=wg0`, `SPT=56446` and `DPT=8080`. Together these locate the failure at the hub's forwarding chain.

### Packet loss

The verifier applies 1% random loss on server to-hub egress, where encrypted application responses leave the server. It captures plaintext TCP on server wg0 before loss. In the timed run above, tc counted 27 drops and tcpdump saw the 1,368-byte sequence range 600834742:600836110 twice in the same connection. TCP recovered and delivered the whole file. Loss counts and timings vary. Offload can group segments differently on retry, so the script's exact-range match can miss retransmissions.

Before cleanup, inspect a fresh run with `sudo tcpdump -nn -S -r /run/wg-nft-lab/loss.pcap`. For a log parser, export kernel messages with `sudo journalctl -k -g 'HUB-FWD-DROP: ' -o cat`.
