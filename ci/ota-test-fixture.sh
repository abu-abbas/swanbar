#!/bin/bash
# Start fixtures before XCTest. Startup time is separate from client deadlines.
set -euo pipefail
umask 077
root="$(mktemp -d)"
ota_pid=
diagnostics_pid=
cleanup() {
    for pid in "$ota_pid" "$diagnostics_pid"; do
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$root"
}
trap cleanup EXIT
mkdir "$root/ota" "$root/diagnostics"
cat > "$root/tls.cnf" <<'EOF'
[req]
distinguished_name = subject
prompt = no
[subject]
CN = SwanBar Test CA
[ca_cert]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[server_cert]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost, IP:127.0.0.1
EOF
openssl=/usr/bin/openssl
"$openssl" req -x509 -newkey rsa:2048 -nodes -days 2 -config "$root/tls.cnf" -extensions ca_cert \
    -keyout "$root/ca.key" -out "$root/ca.pem" >/dev/null 2>&1
"$openssl" req -newkey rsa:2048 -nodes -config "$root/tls.cnf" -subj /CN=localhost \
    -keyout "$root/key.pem" -out "$root/server.csr" >/dev/null 2>&1
"$openssl" x509 -req -in "$root/server.csr" -CA "$root/ca.pem" -CAkey "$root/ca.key" -CAcreateserial \
    -days 1 -extfile "$root/tls.cnf" -extensions server_cert -out "$root/cert.pem" >/dev/null 2>&1
"$openssl" x509 -in "$root/ca.pem" -outform DER -out "$root/ota/cert.der"
cp "$root/cert.pem" "$root/key.pem" "$root/ca.pem" "$root/diagnostics/"
python3 ci/ota-http-fixture.py "$root/ota" "$root/ota/port" "$root/cert.pem" "$root/key.pem" >"$root/ota/server.log" 2>&1 &
ota_pid=$!
python3 ci/diagnostics-https-fixture.py "$root/diagnostics" >"$root/diagnostics/server.log" 2>&1 &
diagnostics_pid=$!
for i in {1..200}; do
    if [ -s "$root/ota/port" ] && [ -s "$root/diagnostics/port" ]; then break; fi
    kill -0 "$ota_pid" "$diagnostics_pid" 2>/dev/null || break
    sleep 0.1
done
if [ ! -s "$root/ota/port" ] || [ ! -s "$root/diagnostics/port" ]; then
    cat "$root/ota/server.log" "$root/diagnostics/server.log" >&2
    echo "HTTPS fixtures failed to start." >&2
    exit 1
fi
SWANBAR_OTA_TEST_FIXTURE="$root/ota" SWANBAR_DIAGNOSTICS_TEST_FIXTURE="$root/diagnostics" "$@"
