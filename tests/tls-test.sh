#!/bin/bash
# Checks crisium's TLS connections against a local node, tls-server.lua, whose certificate names localhost and
# comes from a CA the test makes. crisium must reach it when SSL_CERT_FILE names that CA, and refuse it when it
# names another CA or when the URL names the node by its address.
set -euo pipefail

directory=$(mktemp -d)
trap 'kill "${server:-}" 2>/dev/null || true; rm -rf "$directory"' EXIT

make_ca() {
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" \
        -keyout "$directory/$1.key" -out "$directory/$1.pem" 2>/dev/null
}
make_ca trusted
make_ca other
openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" \
    -keyout "$directory/node.key" -out "$directory/node.csr" 2>/dev/null
openssl x509 -req -days 1 -in "$directory/node.csr" \
    -CA "$directory/trusted.pem" -CAkey "$directory/trusted.key" -CAcreateserial \
    -extfile <(printf 'subjectAltName=DNS:localhost\n') \
    -out "$directory/node.pem" 2>/dev/null

lua5.4 tests/tls-server.lua "$directory/node.pem" "$directory/node.key" "$directory/port" &
server=$!
for _ in $(seq 100); do
    [ -e "$directory/port" ] && break
    sleep 0.1
done
port=$(cat "$directory/port")

SSL_CERT_FILE="$directory/trusted.pem" lua5.4 tests/tls-test.lua "$port" trusted
SSL_CERT_FILE="$directory/other.pem" lua5.4 tests/tls-test.lua "$port" untrusted
