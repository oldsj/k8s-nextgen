#!/usr/bin/env bash
# Run on the measuring machine (Ubuntu 24.04, amd64), in ~/rp. Installs what the comparison
# needs and makes the test certificates and snapshots. Safe to run again.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p work && cd work

# Build tools. aws-lc-sys (rustls's default crypto) compiles C and assembly.
if ! command -v cc >/dev/null || ! command -v cmake >/dev/null || ! command -v jq >/dev/null; then
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq build-essential cmake pkg-config jq
fi

# Rust, pinned.
RUST=1.100.1
if ! [ -x "$HOME/.cargo/bin/rustup" ]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "$RUST"
fi
"$HOME/.cargo/bin/rustup" toolchain install "$RUST" --profile minimal >/dev/null
"$HOME/.cargo/bin/rustup" default "$RUST" >/dev/null

# Go, the version the prototype is built with, for the build-time comparison only.
GO=1.26.5
if ! [ -x "$HOME/go-$GO/go/bin/go" ]; then
  mkdir -p "$HOME/go-$GO"
  curl -sSL "https://go.dev/dl/go$GO.linux-amd64.tar.gz" | tar -xz -C "$HOME/go-$GO"
fi

# The load generator, pinned: oha v1.17.0, the release binary.
OHA=v1.17.0
if ! [ -x ./oha ]; then
  curl -sSL -o oha "https://github.com/hatoo/oha/releases/download/$OHA/oha-linux-amd64"
  chmod +x oha
fi
./oha --version
sha256sum oha

# Certificates: one ECDSA P-256 root, and leaves for a.test, b.test (two of them, to swap)
# and *.w.test.
if ! [ -f ca.pem ]; then
  openssl ecparam -name prime256v1 -genkey -noout -out ca.key
  openssl req -x509 -new -key ca.key -sha256 -days 30 -subj "/CN=rust-proxy spike root" -out ca.pem
  leaf() { # file, names...
    f=$1; shift
    san=$(printf 'DNS:%s,' "$@"); san=${san%,}
    openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out "$f.key"
    openssl req -new -key "$f.key" -subj "/CN=$1" -out "$f.csr"
    openssl x509 -req -in "$f.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -days 30 -sha256 \
      -extfile <(printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n' "$san") -out "$f.pem" 2>/dev/null
    rm "$f.csr"
  }
  leaf a a.test
  leaf b1 b.test
  leaf b2 b.test
  leaf w '*.w.test'
fi

# Snapshots, in the shape of internal/agent/gateway/snapshot.go.
# base: routes a.test, b.test, x.w.test to the backend, and sleepy.w.test whose backend is
# listed but not ready. alt: the same plus a route flip.w.test, and b.test's other certificate.
snap() { # b.test's certificate file, extra route or ""
  jq -n --rawfile a a.pem --rawfile ak a.key --rawfile b "$1.pem" --rawfile bk "$1.key" --rawfile w w.pem --rawfile wk w.key \
    --argjson flip "$2" '{
    gateways: [{name: "gw", address: "127.0.0.1", signed_in_routes: null, routes: ([
      {name: "a", host: "a.test", who: "public", backends: [{addr: "127.0.0.1:9000", ready: true}]},
      {name: "b", host: "b.test", who: "public", backends: [{addr: "127.0.0.1:9000", ready: true}]},
      {name: "x", host: "x.w.test", backends: [{addr: "127.0.0.1:9000", ready: true}]},
      {name: "sleepy", host: "sleepy.w.test", backends: [{addr: "127.0.0.1:9001", ready: false}]}
    ] + $flip)}],
    certs: [
      {names: ["a.test"], cert_pem: $a, key_pem: $ak},
      {names: ["b.test"], cert_pem: $b, key_pem: $bk},
      {names: null, cert_pem: $w, key_pem: $wk}
    ]}' | jq -c .
}
snap b1 '[]' > base.json
snap b2 '[{"name": "flip", "host": "flip.w.test", "backends": [{"addr": "127.0.0.1:9000", "ready": true}]}]' > alt.json
ls -la base.json alt.json
