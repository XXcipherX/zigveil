#!/usr/bin/env bash
# Called once per relay under unshare --net --mount on an ephemeral Actions VM.
set -euo pipefail
[[ $EUID -eq 0 && -n ${SUDO_UID:-} && $(readlink /proc/self/ns/net) != "$(readlink /proc/1/ns/net)" ]]
mkdir -p /run/netns
mount -t tmpfs tmpfs /run/netns
for ns in viewer relay origin; do
    ip netns add "$ns"
    ip -n "$ns" link set lo up
done

# Each bridge egress leads directly to the named receiver. Shape traffic
# there, outside the TCP sender. Both legs use real 1500-byte interfaces.
port() {
    local bridge=$1 dev=$2 ns=$3 addr=$4
    ip link add "$dev" type veth peer name "p$dev"
    ip link set "$dev" master "$bridge"
    ip link set "$dev" mtu 1500 up
    ip link set "p$dev" netns "$ns"
    ip -n "$ns" addr add "$addr/24" dev "p$dev"
    ip -n "$ns" link set "p$dev" mtu 1500 up
    ethtool -K "$dev" tso off gso off gro off
    ip netns exec "$ns" ethtool -K "p$dev" tso off gso off gro off
}
for bridge in west east; do
    ip link add "$bridge" type bridge
    ip link set "$bridge" up
done
port west viewer_in viewer 192.0.2.2
port west front_in relay 192.0.2.1
port east back_in relay 198.51.100.1
port east origin_in origin 198.51.100.2
exec python3 -B -u test/live_stream.py "$@"
