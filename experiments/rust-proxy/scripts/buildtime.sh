#!/usr/bin/env bash
# Run on the measuring machine, in ~/rp, with nothing else running. Cold and one-line-change
# build times for both, and binary sizes. The Go sources are expected in work/first-build
# (cmd, internal, go.mod, go.sum of experiments/first-build).
set -uo pipefail
cd "$(dirname "$0")/.."
. "$HOME/.cargo/env"
GO="$HOME/go-1.26.5/go/bin/go"
t() { local a b; a=$(date +%s%N); "$@" >/dev/null 2>&1 || echo "FAILED: $*" >&2; b=$(date +%s%N); echo "$(( (b - a) / 1000000 )) ms"; }
size() { stat -c '%s bytes' "$1"; }

# Rust. Crates are downloaded first, so the cold build is compile time only. It includes the
# C and assembly of aws-lc-sys.
cargo fetch --locked >/dev/null 2>&1
rm -rf target
echo "rust release, cold:            $(t cargo build --release --locked)"
sed -i 's/^const REDIAL: Duration = Duration::from_secs(1);/const REDIAL: Duration = Duration::from_secs(2);/' src/main.rs
echo "rust release, one line changed: $(t cargo build --release --locked)"
echo "rust dev, cold:                $(t cargo build --locked)"
sed -i 's/^const REDIAL: Duration = Duration::from_secs(2);/const REDIAL: Duration = Duration::from_secs(1);/' src/main.rs
echo "rust dev, one line changed:    $(t cargo build --locked)"
echo "rust check, cold:              $(t cargo check --locked)"
echo "rust check, after a touch:     $(touch src/main.rs; t cargo check --locked)"
cargo build --release --locked >/dev/null 2>&1
echo "rust-proxy, stripped:          $(size target/release/rust-proxy)"
echo "crates compiled:               $(cargo tree --locked -e normal,build --prefix none | sort -u | wc -l)"

# Go. Modules are downloaded first. The cold build starts from an empty build cache, so it
# compiles the standard library too.
cd work/first-build
$GO mod download
export GOCACHE; GOCACHE=$(mktemp -d)
export GOFLAGS=-trimpath CGO_ENABLED=0
echo "go whole binary, cold:         $(t $GO build -ldflags='-s -w' -o ../nextgen-built ./cmd/nextgen)"
sed -i 's/^\tredial        = time.Second$/\tredial        = 2 * time.Second/' internal/agent/gateway/proxy.go
echo "go whole binary, one line:     $(t $GO build -ldflags='-s -w' -o ../nextgen-built ./cmd/nextgen)"
sed -i 's/^\tredial        = 2 \* time.Second$/\tredial        = time.Second/' internal/agent/gateway/proxy.go
$GO build -ldflags='-s -w' -o ../nextgen-built ./cmd/nextgen
echo "nextgen, stripped:             $(size ../nextgen-built)"
# The gateway alone: a main that calls the gateway package and nothing else. It still holds
# sign-in, which the Rust proxy does not have.
mkdir -p cmd/gwonly
cat > cmd/gwonly/main.go <<'EOF'
package main

import (
	"os"

	"github.com/oldsj/k8s-nextgen/internal/agent/gateway"
)

func main() {
	os.Exit(gateway.Run(gateway.Options{Socket: os.Args[1], TestHTTPS: 8443, TestHTTP: 8080}))
}
EOF
GOCACHE=$(mktemp -d)
echo "go gateway alone, cold:        $(t $GO build -ldflags='-s -w' -o ../gwonly ./cmd/gwonly)"
sed -i 's/^\tredial        = time.Second$/\tredial        = 2 * time.Second/' internal/agent/gateway/proxy.go
echo "go gateway alone, one line:    $(t $GO build -ldflags='-s -w' -o ../gwonly ./cmd/gwonly)"
sed -i 's/^\tredial        = 2 \* time.Second$/\tredial        = time.Second/' internal/agent/gateway/proxy.go
$GO build -ldflags='-s -w' -o ../gwonly ./cmd/gwonly
echo "gateway alone, stripped:       $(size ../gwonly)"
echo "go modules in the gateway:     $($GO list -deps ./cmd/gwonly | grep -c '\.')"
