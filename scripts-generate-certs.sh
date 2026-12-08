#!/usr/bin/env bash
# Offline private CA and mTLS certificates. Never upload private keys to git.
set -euo pipefail
umask 077
out="${1:-./private-pair}"
if [[ -e "$out" ]]; then echo "Refusing to overwrite: $out" >&2; exit 1; fi
mkdir -m 700 -p "$out"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$out/ca.key"
openssl req -x509 -new -sha256 -days 365 -key "$out/ca.key" -out "$out/ca.pem" -subj '/CN=Uploadtunell Local Root CA' -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign'
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$out/backhaul.key"
openssl req -new -sha256 -key "$out/backhaul.key" -out "$out/backhaul.csr" -subj '/CN=backhaul.internal'
cat > "$out/server.ext" <<'EXT'
subjectAltName=DNS:backhaul.internal
extendedKeyUsage=serverAuth
keyUsage=digitalSignature
basicConstraints=critical,CA:FALSE
EXT
openssl x509 -req -in "$out/backhaul.csr" -CA "$out/ca.pem" -CAkey "$out/ca.key" -CAcreateserial -out "$out/backhaul.pem" -days 180 -sha256 -extfile "$out/server.ext"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$out/upload-client.key"
openssl req -new -sha256 -key "$out/upload-client.key" -out "$out/client.csr" -subj '/CN=upload-node'
cat > "$out/client.ext" <<'EXT'
extendedKeyUsage=clientAuth
keyUsage=digitalSignature
basicConstraints=critical,CA:FALSE
EXT
openssl x509 -req -in "$out/client.csr" -CA "$out/ca.pem" -CAkey "$out/ca.key" -CAcreateserial -out "$out/upload-client.pem" -days 180 -sha256 -extfile "$out/client.ext"
rm -f "$out"/*.csr "$out"/*.ext "$out"/*.srl
echo "EXIT: ca.pem, backhaul.pem, backhaul.key"
echo "UPLOAD: ca.pem, upload-client.pem, upload-client.key"
echo "OFFLINE ONLY: ca.key"
