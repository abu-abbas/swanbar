#!/bin/bash
# Start the TLS fixture before XCTest, so runner process startup is distinct
# from the downloader's request, inactivity and cancellation deadlines.
set -euo pipefail
umask 077
root="$(mktemp -d)"
server_pid=
cleanup() {
    if [ -n "$server_pid" ]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$root"
}
trap cleanup EXIT
cat > "$root/tls.cnf" <<'EOF'
[req]
distinguished_name = subject
x509_extensions = tls
prompt = no
[subject]
CN = localhost
[tls]
subjectAltName = IP:127.0.0.1
basicConstraints = critical, CA:TRUE
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 1 -config "$root/tls.cnf" \
    -keyout "$root/key.pem" -out "$root/cert.pem" >/dev/null 2>&1
/usr/bin/openssl x509 -in "$root/cert.pem" -outform DER -out "$root/cert.der"
python3 ci/ota-http-fixture.py "$root" "$root/port" "$root/cert.pem" "$root/key.pem" >"$root/server.log" 2>&1 &
server_pid=$!
for i in {1..200}; do
    if [ -s "$root/port" ]; then break; fi
    kill -0 "$server_pid" 2>/dev/null || break
    sleep 0.1
done
if [ ! -s "$root/port" ]; then
    cat "$root/server.log" >&2
    echo "OTA HTTPS fixture failed to start." >&2
    exit 1
fi
SWANBAR_OTA_TEST_FIXTURE="$root" "$@"
