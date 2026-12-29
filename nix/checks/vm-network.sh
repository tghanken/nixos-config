#!/usr/bin/env bash
# Run from the repo root. Only the outer shell needs access to the Nix daemon.
set -euo pipefail
host=$(timeout 600 nix build --no-link --print-out-paths .#nixosConfigurations.hercules.config.system.build.toplevel)

port_rules=$(timeout 600 nix build --no-link --print-out-paths .#checks.x86_64-linux.local-route)/lab.nft
browser=$(timeout 600 nix build --no-link --print-out-paths .#checks.x86_64-linux.lab-private-browser)
client=$(id -u stockhouse)
desktop=$(id -u tghanken)

# PID namespace teardown also cleans up the listeners and their network namespaces.
# Subordinate IDs let the probes run as other users.
timeout 30 unshare -Urnpf --map-auto --mount-proc bash -seu -- "$host" "$port_rules" "$client" "$browser" "$desktop" <<'TEST'
host=$1 port_rules=$2 client=$3 browser=$4 desktop=$5
echo 1 >/proc/sys/net/ipv4/ip_forward
declare -A nodes
add_node() {
  local name=$1 dev=$2 net=$3 pid
  unshare -n sleep 60 &
  pid=$!
  nodes[$name]=$pid
  while [[ /proc/self/ns/net -ef /proc/$pid/ns/net ]]; do sleep 0.01; done
  if [[ $dev == br-* ]]; then
    ip link add "$dev" type bridge
    ip link add "tap-$name" type veth peer name eth0 netns "$pid"
    ip link set "tap-$name" master "$dev" up
  else
    ip link add "$dev" type veth peer name eth0 netns "$pid"
  fi
  ip addr add "$net.1/30" dev "$dev"
  ip link set "$dev" up
  nsenter -t "$pid" -n ip addr add "$net.2/30" dev eth0
  nsenter -t "$pid" -n ip link set eth0 up
  nsenter -t "$pid" -n ip route add default via "$net.1"
  nsenter -t "$pid" -n socat TCP4-LISTEN:22,reuseaddr,fork EXEC:cat &
}
add_node lab br-lab 10.77.0
add_node web br-web 10.77.1
add_node uplink enp191s0 192.168.1
ip route add default via 192.168.1.2
nsenter -t "${nodes[uplink]}" -n ip addr add 203.0.113.1/32 dev eth0
socat TCP4-LISTEN:8080,reuseaddr,fork EXEC:cat &

gateway_arp() {
  nsenter -t "${nodes[$1]}" -n arping -q -f -I eth0 -c 2 -w 2 "$2"
}

# Reproduce the wrong-bridge reply before applying the host configuration.
gateway_arp web 10.77.0.1
for name in lab web; do
  grep "^net\.ipv4\.conf\.br-$name\.arp_" "$host/etc/sysctl.d/60-nixos.conf" | sysctl -p -
  [[ $(sysctl -n "net.ipv4.conf.br-$name.arp_announce") == 2 ]]
done
gateway_arp lab 10.77.0.1
gateway_arp web 10.77.1.1
if gateway_arp web 10.77.0.1 || gateway_arp lab 10.77.1.1; then
  echo "Guest received an ARP reply for another bridge's gateway" >&2
  exit 1
fi

probe() {
  local expected=$1 source=$2 address=$3 port=${4:-22} user=${5:-}
  local -a run=()
  if [[ $source != host ]]; then run=(nsenter -t "${nodes[$source]}" -n); fi
  if [[ -n $user ]]; then run+=(setpriv --reuid="$user" --regid="$user" --clear-groups); fi
  echo "$source${user:+ as $user} -> $address:$port ($expected)"
  "${run[@]}" python3 - "$address" "$port" "$expected" <<'PY'
import socket, sys
address, port, expected = sys.argv[1:]
try:
    with socket.create_connection((address, int(port)), timeout=0.6):
        assert expected == "allow", "unexpected connection"
except TimeoutError:
    assert expected == "drop", "unexpected timeout"
PY
}

# Positive controls prove all blocked paths were routable before filtering.
paths() {
  probe "$1" web 10.77.0.2
  probe "$1" lab 10.77.1.2
  probe "$1" web 192.168.1.2
  probe "$1" lab 192.168.1.2
  probe "$1" uplink 10.77.1.2
  probe "$1" web 10.77.0.1 8080
  probe "$1" web 10.77.1.1 8080
}
paths allow
for name in lab web; do
  unit=$host/etc/systemd/system/$name.service
  rules=$(sed -n 's|^ExecStartPre=+.*/nft -f ||p' "$unit")
  "$host/sw/bin/nft" -f "$rules"
done
paths drop
probe allow lab 10.77.0.1 8080
probe allow host 10.77.0.2
probe allow host 10.77.1.2
probe allow lab 203.0.113.1
probe allow web 203.0.113.1

# The cache's local route: with its port declared, only the stockhouse user
# reaches it.
nsenter -t "${nodes[lab]}" -n socat TCP4-LISTEN:443,reuseaddr,fork EXEC:cat &
nsenter -t "${nodes[web]}" -n socat TCP4-LISTEN:443,reuseaddr,fork EXEC:cat &
nsenter -t "${nodes[lab]}" -n socat TCP4-LISTEN:8443,reuseaddr,fork EXEC:cat &
"$host/sw/bin/nft" -f "$port_rules"
sleep 0.2
probe allow host 10.77.0.2 443 "$client"
probe drop host 10.77.0.2 443 "$desktop"
probe drop host 10.77.0.2 443
probe drop web 10.77.0.2 443
probe allow host 10.77.0.2

# Exercise both transactions of lab-private-browser against a running guest.
"$host/sw/bin/nft" -f "$browser/closed.nft"
probe drop host 10.77.0.2 443 "$desktop"
"$host/sw/bin/nft" -f "$browser/open.nft"
probe allow host 10.77.0.2 443 "$desktop"
probe drop host 10.77.0.2 443 "$client"
probe drop host 10.77.0.2 443
probe drop host 10.77.0.2 443 65534
probe drop host 10.77.0.2 8443 "$desktop"
probe drop host 10.77.1.2 443 "$desktop"
probe drop web 10.77.0.2 443
probe drop uplink 10.77.0.2 443
"$host/sw/bin/nft" -f "$browser/closed.nft"
probe drop host 10.77.0.2 443 "$desktop"
probe drop host 10.77.0.2 443 "$client"
probe allow host 10.77.0.2
probe allow lab 10.77.0.1 8080
TEST
