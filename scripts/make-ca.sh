#!/usr/bin/env bash
set -euo pipefail
: "${MENDER_SERVER_DOMAIN:=mender.homework.test}"
PARENT="${MENDER_SERVER_DOMAIN#*.}"               # homework.test
CA_DIR="${CA_DIR:-$HOME/homework-ca}"
mkdir -p "$CA_DIR"; chmod 700 "$CA_DIR"; cd "$CA_DIR"

[ -f ca.key ] || openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
  -keyout ca.key -out ca.crt -subj "/CN=Mender Homework Lab CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "nameConstraints=critical,permitted;DNS:${PARENT}"

cat > server.ext <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${MENDER_SERVER_DOMAIN}
EOF
openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=${MENDER_SERVER_DOMAIN}"
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -days 825 -sha256 -extfile server.ext -out server.crt
openssl verify -CAfile ca.crt server.crt
echo "CA cert: $CA_DIR/ca.crt  (server.crt/key are for the k3s ingress)"
