#!/usr/bin/env bash
# Root part of the OpenVPN end-to-end test of the project network
# (`smoke_openvpn_*` in core/crates/orchestration/src/project_network.rs).
#
#   sudo [E2E_PROTO=udp|tcp] [E2E_DIR=/tmp/openvpn-e2e] core/scripts/openvpn-e2e.sh up   # server + client files in $E2E_DIR
#   sudo core/scripts/openvpn-e2e.sh down    # remove everything it made
#
# Makes a network namespace `vpnsrv` joined to the host by a veth pair (host 10.99.0.1,
# server 10.99.0.2), an OpenVPN server in it (UDP or TCP 1194, tun, 10.8.0.0/24, redirect-gateway,
# user alice / password secret, no client certificate), and an HTTP server on 10.8.0.1:8080 that
# answers "reachable-only-through-the-vpn". `vpn.test` is added to /etc/hosts.
# Then run, as a regular user:
#   AGENTBOARD_OPENVPN_E2E=<E2E_DIR> AGENTBOARD_EXE=<agentboard> <test binary> --ignored --test-threads=1 smoke_openvpn
set -euo pipefail

DIR=${E2E_DIR:-/tmp/openvpn-e2e}
PROTO=${E2E_PROTO:-udp}
NS=vpnsrv
HOST_IP=10.99.0.1
SERVER_IP=10.99.0.2
MARK="# openvpn-e2e"

down() {
  [ -f "$DIR/openvpn.pid" ] && kill "$(cat "$DIR/openvpn.pid")" 2>/dev/null || true
  [ -f "$DIR/http.pid" ] && kill "$(cat "$DIR/http.pid")" 2>/dev/null || true
  sleep 1
  if ip netns list | grep -q "^$NS"; then
    ip netns pids "$NS" 2>/dev/null | xargs -r kill 2>/dev/null || true
    ip netns del "$NS" || true
  fi
  ip link del vsrv-h 2>/dev/null || true
  sed -i "/$MARK/d" /etc/hosts
  rm -rf "$DIR"
}

up() {
  down
  mkdir -p "$DIR/pki"
  chmod 755 "$DIR"
  chmod 666 /dev/net/tun 2>/dev/null || true
  ip netns add "$NS"
  ip link add vsrv-h type veth peer name vsrv-s
  ip link set vsrv-s netns "$NS"
  ip addr add "$HOST_IP/24" dev vsrv-h
  ip link set vsrv-h up
  ip -n "$NS" addr add "$SERVER_IP/24" dev vsrv-s
  ip -n "$NS" link set vsrv-s up
  ip -n "$NS" link set lo up
  echo "$SERVER_IP vpn.test $MARK" >> /etc/hosts

  cd "$DIR/pki"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=e2e-ca" -keyout ca.key -out ca.crt 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=vpn.test" -keyout server.key -out server.csr 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:vpn.test\n' > ext.cnf
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile ext.cnf -out server.crt 2>/dev/null
  openssl dhparam -dsaparam -out dh.pem 2048 2>/dev/null
  cd "$DIR"

  cat > verify.sh <<'VERIFY'
#!/bin/sh
# via-file: $1 holds the username and the password
dir=$(dirname "$0")
user=$(sed -n 1p "$1"); pass=$(sed -n 2p "$1")
echo "$(date +%s) attempt user=$user" >> "$dir/auth-attempts.log"
[ "$user" = alice ] && [ "$pass" = secret ]
VERIFY
  chmod 755 verify.sh
  : > auth-attempts.log
  chmod 666 auth-attempts.log

  cat > server.conf <<EOF
local $SERVER_IP
port 1194
proto $PROTO
dev tun
server 10.8.0.0 255.255.255.0
topology subnet
ca $DIR/pki/ca.crt
cert $DIR/pki/server.crt
key $DIR/pki/server.key
dh $DIR/pki/dh.pem
verify-client-cert none
username-as-common-name
auth-user-pass-verify $DIR/verify.sh via-file
script-security 2
push "redirect-gateway def1"
push "dhcp-option DNS 10.8.0.1"
keepalive 10 60
persist-key
persist-tun
verb 3
status $DIR/status.log
log $DIR/server.log
writepid $DIR/openvpn.pid
management $DIR/mgmt unix
EOF
  : > server.log
  ip netns exec "$NS" openvpn --config server.conf --daemon
  for _ in $(seq 1 50); do
    [ -S "$DIR/mgmt" ] && chmod 666 "$DIR/mgmt"
    ip netns exec "$NS" ip -4 addr show tun0 2>/dev/null | grep -q 10.8.0.1 && break
    sleep 0.2
  done
  ip netns exec "$NS" ip -4 addr show tun0 | grep -q 10.8.0.1 || { cat server.log; echo "server tun0 never came up" >&2; exit 1; }

  echo "reachable-only-through-the-vpn" > index.html
  ip netns exec "$NS" python3 -m http.server 8080 --bind 10.8.0.1 --directory "$DIR" >"$DIR/http.log" 2>&1 &
  echo $! > http.pid

  {
    echo "client"
    echo "dev tun"
    echo "proto $PROTO"
    echo "remote vpn.test 1194"
    echo "nobind"
    echo "persist-key"
    echo "auth-user-pass"
    echo "remote-cert-tls server"
    echo "verb 3"
    echo "<ca>"; cat pki/ca.crt; echo "</ca>"
  } > client.ovpn
  chmod 644 client.ovpn server.log index.html
  echo "ready: $DIR (client.ovpn, auth-attempts.log, server.log)"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  *) echo "usage: $0 up|down" >&2; exit 2 ;;
esac
