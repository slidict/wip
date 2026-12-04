#!/usr/bin/env bash
set -euo pipefail

image=${1:?usage: smoke.sh IMAGE}
alpine=alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
fixture=$(dirname "${BASH_SOURCE[0]}")/rules.v4
prefix=wip-egress-smoke-$$
uplink=$prefix-b-uplink
sandbox=$prefix-a-sandbox
other_network=$prefix-c-other
gateway=$prefix-gateway
client=$prefix-client
other=$prefix-other
subnet=10.231.0.0/24
next_hop=10.231.0.1
uplink_gateway=10.231.1.1
resolver=1.1.1.1
discovery_url=https://api.ipify.org
probe_port=18080
host_probe_port=18081
host_listener_pid=

cleanup() {
    if [[ -n $host_listener_pid ]]; then
        kill "$host_listener_pid" 2>/dev/null || true
        wait "$host_listener_pid" 2>/dev/null || true
    fi
    docker rm -f "$client" "$gateway" "$other" >/dev/null 2>&1 || true
    docker network rm "$sandbox" "$uplink" "$other_network" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
    printf 'smoke test: %s\n' "$*" >&2
    docker logs "$gateway" >&2 || true
    exit 1
}

create_gateway() {
    local gateway_subnet=$1 discovery=$2 rules
    if [[ -z $discovery ]]; then
        rules=$(sed '/^-A WIP-PUBLIC /d' "$fixture" | base64 -w 0)
    else
        rules=$(base64 -w 0 < "$fixture")
    fi
    docker create --name "$gateway" --network "$uplink" \
        --cap-drop ALL --cap-add NET_ADMIN --dns "$resolver" \
        --env "WIP_EGRESS_SUBNET=$gateway_subnet" \
        --env "WIP_EGRESS_ADDRESS=$next_hop" \
        --env WIP_EGRESS_UPLINK_SUBNET=10.231.1.0/24 \
        --env "WIP_EGRESS_UPLINK_GATEWAY=$uplink_gateway" \
        --env "WIP_EGRESS_RULES=$rules" \
        --env "WIP_EGRESS_DISCOVERY=$discovery" \
        --env WIP_EGRESS_INTERVAL=30 "$image" >/dev/null
    docker network connect "$sandbox" "$gateway"
    docker start "$gateway" >/dev/null
}

state_value() {
    sed -n "s/^$1=//p" <<< "$state"
}

wait_ready() {
    local attempt default_route
    for ((attempt = 0; attempt < 60; attempt++)); do
        if docker exec "$gateway" ip -o -4 addr show dev wipin 2>/dev/null |
                grep -F " $next_hop/24 " >/dev/null &&
                state=$(docker exec "$gateway" cat /run/wip-egress/state 2>/dev/null); then
            default_route=$(docker exec "$gateway" ip -4 route show default |
                sed 's/[[:blank:]]*$//')
            [[ $default_route == "default via $uplink_gateway dev wipout" ]] ||
                fail "expected exactly one default route through wipout"
            return
        fi
        [[ $(docker inspect -f '{{.State.Running}}' "$gateway") == true ]] ||
            fail "gateway exited before readiness"
        sleep 1
    done
    fail "gateway did not become ready"
}

assert_public_addresses() {
    python3 - "$1" "$fixture" <<'PY'
import ipaddress
import pathlib
import re
import sys

fixture = pathlib.Path(sys.argv[2]).read_text()
reserved = [
    ipaddress.IPv4Network(cidr)
    for cidr in re.findall(r"^-A FORWARD -d (\S+) -i wipin -j REJECT ", fixture, re.M)
]
try:
    addresses = [ipaddress.IPv4Address(value) for value in sys.argv[1].split(" ")]
except ValueError:
    sys.exit(1)
sys.exit(any(address in network for address in addresses for network in reserved))
PY
}

assert_filter() {
    local status=$1 discovery=$2 public expected address
    [[ $(state_value status) == "$status" ]] || fail "unexpected gateway status"
    [[ $(state_value discovery) == "$discovery" ]] || fail "unexpected discovery state"
    [[ $(state_value updated) =~ ^[0-9]+$ ]] || fail "invalid state timestamp"
    public=$(state_value public)
    if [[ $status == active && $discovery == enabled ]]; then
        assert_public_addresses "$public" || fail "invalid discovered public IPv4 addresses"
    else
        [[ -z $public ]] || fail "unexpected discovery addresses"
    fi

    if [[ $status == blocked ]]; then
        expected=$(cat "$fixture")
    else
        expected=$(
            sed '/^-A WIP-PUBLIC /d; /^COMMIT$/d' "$fixture"
            for address in $public; do
                printf '%s\n' "-A WIP-PUBLIC -d $address/32 -j REJECT --reject-with icmp-admin-prohibited"
            done
            printf '%s\n' COMMIT
        )
    fi
    diff -u <(printf '%s\n' "$expected") \
        <(docker exec "$gateway" iptables-save -t filter |
            sed -E '/^#/d; s/\[[0-9]+:[0-9]+\]/[0:0]/g') ||
        fail "filter rules differ from the fixture"
}

inspect_address() {
    docker inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$1"
}

tcp() {
    docker exec "$1" nc -z -w 3 "$2" "$3"
}

start_listener() {
    docker exec -d "$1" nc -lk -p "$2" -e /bin/cat
    local attempt
    for ((attempt = 0; attempt < 10; attempt++)); do
        if tcp "$1" 127.0.0.1 "$2"; then
            return
        fi
        sleep 1
    done
    fail "TCP probe failed on the listener's loopback"
}

assert_blocked_tcp() {
    tcp "$client" 127.0.0.1 "$probe_port" || fail "TCP probe failed on client loopback"
    if tcp "$client" "$1" "$2"; then
        fail "TCP reached $1:$2"
    fi
}

assert_host_blocked() {
    local address=$1 attempt
    for ((attempt = 0; attempt < 10; attempt++)); do
        kill -0 "$host_listener_pid" 2>/dev/null ||
            fail "host listener failed to start on port $host_probe_port"
        if tcp "$gateway" "$address" "$host_probe_port"; then
            assert_blocked_tcp "$address" "$host_probe_port"
            return
        fi
        sleep 1
    done
    fail "gateway could not reach the host listener at $address:$host_probe_port"
}

assert_egress() {
    tcp "$client" "$resolver" 443 || fail "public TCP failed"
    docker exec "$client" timeout 10 nslookup example.com || fail "configured DNS failed"
}

python3 - "$host_probe_port" <<'PY' &
import socket
import sys

with socket.socket() as listener:
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("0.0.0.0", int(sys.argv[1])))
    listener.listen()
    while True:
        connection, _ = listener.accept()
        connection.close()
PY
host_listener_pid=$!

docker network create -o com.docker.network.bridge.inhibit_ipv4=true \
    -o com.docker.network.bridge.enable_ip_masquerade=false \
    --subnet "$subnet" --gateway "$next_hop" "$sandbox" >/dev/null
docker network create --subnet 10.231.1.0/24 --gateway "$uplink_gateway" "$uplink" >/dev/null
docker network create --subnet 10.231.2.0/24 "$other_network" >/dev/null

create_gateway "$subnet" ""
wait_ready
assert_filter active disabled
docker exec "$gateway" iptables -t nat -C POSTROUTING -s "$subnet" -o wipout -j MASQUERADE
for chain in INPUT FORWARD OUTPUT; do
    docker exec "$gateway" ip6tables -S "$chain" | grep -Fx -- "-P $chain DROP"
done
docker_mac=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$sandbox\").MacAddress}}" "$gateway")
gateway_mac=$(docker exec "$gateway" ip -o link show dev wipin |
    awk '{for (i=1; i<NF; i++) if ($i == "link/ether") print $(i+1)}')
[[ -n $docker_mac && $gateway_mac == 02:* && $gateway_mac != "$docker_mac" ]] ||
    fail "wipin does not have a new locally administered MAC"
docker logs "$gateway" | awk '
    /rules applied/ && !rules {rules = NR}
    /address exposed/ && !address {address = NR}
    END {exit !(rules && address && rules < address)}
' || fail "address exposure was not logged after rule application"

docker run -d --name "$client" --network "$sandbox" --cap-drop ALL --dns "$resolver" \
    "$alpine" sleep 3600 >/dev/null
docker run -d --name "$other" --network "$other_network" --cap-drop ALL \
    "$alpine" sleep 3600 >/dev/null

start_listener "$client" "$probe_port"
start_listener "$gateway" "$probe_port"
start_listener "$other" "$probe_port"
assert_egress

other_address=$(inspect_address "$other" "$other_network")
sandbox_address=$(inspect_address "$gateway" "$sandbox")
uplink_address=$(inspect_address "$gateway" "$uplink")
for address in "$next_hop" "$sandbox_address" "$uplink_address"; do
    tcp "$gateway" "$address" "$probe_port" || fail "gateway listener is unavailable on $address"
    assert_blocked_tcp "$address" "$probe_port"
done
tcp "$other" "$other_address" "$probe_port" || fail "other bridge listener is unavailable"
assert_blocked_tcp "$other_address" "$probe_port"
assert_host_blocked "$uplink_gateway"
assert_host_blocked 172.17.0.1
# The test does not control this endpoint. This extra probe alone cannot prove filtering.
assert_blocked_tcp 169.254.169.254 80

# The Docker DNS stub listens on the client's loopback.
docker exec "$client" timeout 10 nslookup example.com 127.0.0.11
if docker exec "$client" timeout 10 nslookup example.com 8.8.8.8; then
    fail "an undeclared DNS resolver answered"
fi

# A valid route syntax and loopback probe make a missing ip applet distinguishable.
docker exec "$client" ip route show
if route_error=$(docker exec "$client" ip route add 192.0.2.1/32 dev lo 2>&1); then
    fail "client can change routes"
fi
[[ $route_error == *"Operation not permitted"* ]] || fail "unexpected route error: $route_error"

docker stop -t 3 "$gateway" >/dev/null
[[ $(docker inspect -f '{{.State.ExitCode}}' "$gateway") == 0 ]] ||
    fail "gateway did not stop cleanly"
assert_blocked_tcp "$resolver" 443
docker start "$gateway" >/dev/null
wait_ready
assert_filter active disabled
started_at=$(docker inspect -f '{{.State.StartedAt}}' "$gateway")
started_epoch=$(date -d "$started_at" +%s)
(( $(state_value updated) >= started_epoch )) || fail "gateway state predates the restart"
# Allow the client to learn the new gateway MAC after restarting.
for ((attempt = 0; attempt < 10; attempt++)); do
    if tcp "$client" "$resolver" 443; then
        break
    fi
    sleep 1
done
assert_egress
docker rm -f "$gateway" >/dev/null

create_gateway invalid ""
[[ $(timeout 30 docker wait "$gateway") =~ ^[1-9][0-9]*$ ]] ||
    fail "invalid input did not cause a non-zero exit"
assert_blocked_tcp "$resolver" 443
docker rm "$gateway" >/dev/null

create_gateway "$subnet" https://invalid.invalid
wait_ready
assert_filter blocked enabled
assert_blocked_tcp "$resolver" 443
docker rm -f "$gateway" >/dev/null

if curl -fsS --max-time 10 "$discovery_url" >/dev/null; then
    create_gateway "$subnet" "$discovery_url"
    wait_ready
    assert_filter active enabled
else
    printf 'Skipping successful discovery: %s is unreachable from the runner.\n' "$discovery_url"
fi

printf 'Gateway smoke test passed.\n'
