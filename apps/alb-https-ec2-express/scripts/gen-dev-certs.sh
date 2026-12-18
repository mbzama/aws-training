#!/usr/bin/env bash
# Generate a self-signed TLS pair for running the API locally on HTTPS.
# The same thing happens on the EC2 instance via Terraform user_data.
set -euo pipefail

CERT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/certs"
mkdir -p "$CERT_DIR"

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$CERT_DIR/server.key" \
  -out "$CERT_DIR/server.crt" \
  -days 365 \
  -subj "/CN=localhost/O=AWS Training" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"

chmod 600 "$CERT_DIR/server.key"

echo "Wrote $CERT_DIR/server.key and $CERT_DIR/server.crt"
