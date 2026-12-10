# Spike: the gateway's L7 proxy in Rust, beside the Go one

Date: 2026-12-10. The prototype is written in Go. A clean rewrite may follow it, and Rust is a candidate. Rust's case on memory and on having no garbage collector is taken as given. The open question is the part Go is known for: serving HTTP, and the network plumbing around it. This spike builds the gateway's proxy in Rust, runs it beside the prototype's Go gateway on the same routes, certificates and test app, and then reads what the rest of the node's networking would need from Rust's libraries.

Everything ran on **a 4-CPU amd64 VM under nested virtualisation on one AMD machine**. Every number in this note is from that one machine, with the load generator, the proxy and the test app sharing its four CPUs. Nothing was measured on bare metal, across a network, or inside a sandbox. Code: `experiments/rust-proxy/`.

The Rust proxy was written in one sitting by an AI coding agent that knows both languages. "Easy" and "hard" below describe the libraries and the language, not how long a person new to Rust would take.

## The finding that matters most

**Serving HTTP is not a reason to stay with Go. On this machine the Rust proxy used about half the CPU per request of the Go gateway as written, and about 60% of it once the Go gateway's reverse proxy is given a buffer pool, six lines a Go programmer would add (the independent check's figure, one run). It used a little over half the memory per connection, in about the same number of lines for the parts rebuilt (860 against 925), on HTTP and TLS libraries that are mature. What Go's standard library has and Rust's libraries lack is a finished reverse proxy and a set of safe defaults: in Rust those were about 130 lines and a handful of settings, written by hand, and an independent probe found two places where they differ from the Go gateway and RFC 9112: a request with two Host lines is served, and a 70 KiB header passes the 64 KiB limit. For the node's network plumbing Rust shows no gain, and its libraries are thinner.**

- **The Rust proxy passed the same 17 checks as the Go gateway.** They run against both from one snapshot file: certificates by server name, HTTP/1.1 and HTTP/2, the refusals, the forwarded and stripped headers, a WebSocket held open across a route change and a certificate replacement, a bad certificate pair, the stop. Sign-in at the gateway was not rebuilt. On inputs outside the checks it differs: see "Verification" at the end.
- **It used less CPU, and less memory per connection.** Per proxied request, 71 µs of CPU against 146 µs over HTTP/1.1 and 68 µs against 176 µs over HTTP/2, against the Go gateway as the prototype has it. Against the Go gateway with a buffer pool for its reverse proxy, 71 against 114 µs and 72 against 131 µs (the independent check's figures, one run). At 5,000 requests a second its 99th percentile was 0.7 ms against 1.8 ms, measured only against the Go gateway as the prototype has it. Per open TLS connection, about 24 KiB against about 40 KiB.
- **Idle memory is not a reason for Rust.** The Rust proxy sits at 6.2 MiB resident and the prototype's binary in its gateway mode at 18.9 MiB, but the Go gateway built as a binary of its own sits at 7.3 MiB (one run). The gap is the rest of the prototype's binary, not the gateway and not Go.
- **After a burst of connections the Go gateway gave memory back and the Rust proxy did not.** Three minutes after 10,000 connections closed, the Go gateway had fallen from 433 MiB to 158 MiB. The Rust proxy, on glibc's allocator as it comes, stayed at 232 MiB. One allocator setting brought it to 78 MiB at the price of a higher peak. One run each.
- **Route changes cost neither proxy anything that could be measured.** With 100 changes a second, each adding or removing a route and replacing a certificate, no request failed in either and no percentile moved outside its run-to-run range.
- **Go builds faster.** A cold build took 38 s against 8.5 s for the gateway alone, and a rebuild after one changed line took 4.8 s optimised or 0.7 s unoptimised against 0.4 s. The Rust proxy is 860 lines; nothing here says what a rebuild costs at the size of the prototype.
- **The comparison leans on three things, and all were tried: the idle-connection limit, the collector, and the reverse proxy's copy buffer, which the Go gateway allocates fresh for every response.** With the limit on idle connections to an instance raised from 16 to 256 in both, the gap grew (40 µs against 125 µs per request). With Go's garbage collector told to run a quarter as often (`GOGC=400`), the Go gateway served 31% more requests for 12 MiB more memory. With the buffer pool and `GOGC=400` the Go gateway used 99 and 115 µs a request against Rust's 71 and 72 (the independent check's figures, one run). None closes the gap.
- **The libraries for the rest of the node's networking exist, and the four that were probed worked,** with gaps that have to be written around. The ACME crate was read and not run. The weakest is WireGuard configuration. nftables has no mature permissively licensed netlink crate: those that exist (`nlink`, `netlink-bindings` and several smaller ones) are under a year old with at most two dependents, and were not tried. So rules go through the `nft` binary, which is what the Go prototype does today.

## Answers

Medians of three passes with the range in brackets, unless a line says it is one run.

- **Resident memory, idle:** Rust 6.2 MiB (6.1 to 6.3), Go 18.9 MiB (18.9 to 19.0). The Go figure is the prototype's whole binary in its gateway mode. The gateway package alone in a binary of its own: 7.3 MiB, one run.
- **With 1,000 open connections:** Rust 31.3 MiB (31.0 to 31.4), Go 62.1 MiB (61.0 to 63.0). **With 10,000:** Rust 236.9 MiB (236.6 to 237.5), Go 412.3 MiB (407.9 to 437.6).
- **After they close,** one run: Go 433 MiB while open, the same 60 s after the close, 158 MiB after 180 s. Rust 232 MiB while open and 232 MiB after 180 s. Rust with `MALLOC_MMAP_THRESHOLD_=4096`: 290 MiB while open, 78 MiB 10 s after the close.
- **Requests a second, 64 at once, HTTP/1.1 keep-alive:** Rust 31,645 (31,329 to 32,145), Go 17,046 (16,620 to 17,575). **HTTP/2:** Rust 33,541 (32,133 to 33,906), Go 14,136 (13,885 to 14,674). The load generator and the test app share the CPUs, so these are figures for the whole machine.
- **Proxy CPU per request at full load:** Rust 71 µs (69 to 71) over HTTP/1.1 and 68 µs (68 to 70) over HTTP/2; Go as the prototype has it, with no buffer pool on its reverse proxy, 146 µs (141 to 146) and 176 µs (172 to 177). Against the Go gateway with a buffer pool, the independent check measured 114 and 131 µs against Rust's 71 and 72, one run: Rust at about 60% of Go's CPU, not half.
- **Latency at 5,000 requests a second, HTTP/1.1:** median 0.38 ms against 0.49 ms; 99th percentile 0.71 ms (0.67 to 0.74) against 1.80 ms (1.66 to 2.21); 99.9th 14.4 ms (13.4 to 16.4) against 25.3 ms (18.0 to 27.7). The 99.9th is the machine's scheduling in both.
- **During one route change, and during 100 a second:** inside the same ranges for both, with no failed request. Each applied all 1,602 snapshots it was sent in a pass.
- **A new TLS connection to first byte:** median 0.93 ms (0.91 to 0.94) for Rust, 1.11 ms (1.11 to 1.14) for Go; 99th percentile 1.6 ms (1.2 to 2.1) and 1.7 ms (1.6 to 1.8).
- **Binary, stripped:** Rust 6.5 MB; Go 7.5 MB for the gateway alone and 22.5 MB for the whole prototype.
- **Cold build:** Rust 38.4 s optimised, 21.8 s unoptimised; Go 8.5 s for the gateway alone, 22.3 s for the whole prototype. **After one changed line:** Rust 4.8 s optimised, 0.7 s unoptimised; Go 0.4 s and 1.4 s. One run each.
- **The stop:** with a request in flight that had 0.7 s left, Rust exited 0.71 s after SIGTERM and Go 1.08 s. One run.
- **The hold:** a request to an instance that started listening 1 s later was answered after 1,010 ms. With no instance it got its 503 after 3,015 ms against a 3,000 ms limit. One run.

## Setup

**Machine.** A 4-CPU amd64 VM with 8 GiB of memory under nested virtualisation, Ubuntu 24.04, kernel 6.8.0. Everything talks over loopback. The open-file limit was raised to 100,000 for every process (`ulimit -n 100000`).

**The Go gateway.** The prototype's own binary, `nextgen gateway`, built from this worktree on the laptop with Go 1.26.5: `CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' ./cmd/nextgen`. It ran with its test hook for ports and its normal socket: `NEXTGEN_TEST_HOOKS=1 nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080`. It is built on Go's standard library: `net/http`, `httputil.ReverseProxy` and `crypto/tls`.

**The Rust proxy.** Rust 1.100.1, `cargo build --release --locked`, with `opt-level = 3` and symbols stripped. The allocator is glibc's, as it comes. Versions are pinned in `Cargo.lock`:

| Crate | Version | Licence | What it does here |
|---|---|---|---|
| [tokio](https://crates.io/crates/tokio) | 1.54.1 | MIT | the async runtime, sockets, timers, signals |
| [hyper](https://crates.io/crates/hyper) | 1.13.1 | MIT | HTTP/1.1 and HTTP/2, server and client connections |
| [hyper-util](https://crates.io/crates/hyper-util) | 0.1.22 | MIT | the server that picks HTTP/1.1 or HTTP/2, graceful shutdown, the pooled client |
| [h2](https://crates.io/crates/h2) | 0.4.21 | MIT | HTTP/2 framing, under hyper |
| [rustls](https://crates.io/crates/rustls) | 0.23.48 | Apache-2.0 OR ISC OR MIT | TLS 1.2 and 1.3 |
| [tokio-rustls](https://crates.io/crates/tokio-rustls) | 0.26.6 | MIT OR Apache-2.0 | rustls on tokio sockets |
| [aws-lc-rs](https://crates.io/crates/aws-lc-rs) | 1.19.0 | ISC AND (Apache-2.0 OR ISC) | rustls's default cryptography; C and assembly underneath (`aws-lc-sys` 0.47.0) |
| [rustls-webpki](https://crates.io/crates/rustls-webpki) | 0.103.17 | ISC | reads the DNS names out of a certificate |
| [arc-swap](https://crates.io/crates/arc-swap) | 1.9.5 | MIT OR Apache-2.0 | the route table behind one atomic pointer |
| [tokio-util](https://crates.io/crates/tokio-util) | 0.7.20 | MIT | cancellation tokens |
| [serde](https://crates.io/crates/serde), [serde_json](https://crates.io/crates/serde_json) | 1.0.230, 1.0.157 | MIT OR Apache-2.0 | the snapshot's JSON |
| [http-body-util](https://crates.io/crates/http-body-util), [bytes](https://crates.io/crates/bytes) | 0.1.5, 1.12.2 | MIT | body types |
| [sha1](https://crates.io/crates/sha1), [base64](https://crates.io/crates/base64) | 0.10.7, 0.22.1 | MIT OR Apache-2.0 | the WebSocket handshake's answer |

The whole tree is 79 crates, build scripts included. `cargo tree --format '{p}|{l}'` lists their licences: MIT, Apache-2.0, ISC, BSD-3-Clause, Unicode-3.0 and the mix `aws-lc-sys` declares for the C library it carries (ISC, Apache-2.0, MIT, BSD-3-Clause, MIT-0). None is copyleft.

**Why hyper and not a framework.** [Pingora](https://github.com/cloudflare/pingora) 0.9.1 is the obvious framework for a proxy. It was not used, for two reasons read from its sources. Its TLS on rustls is marked in its own [`Cargo.toml`](https://github.com/cloudflare/pingora/blob/main/pingora/Cargo.toml): "⚠️ _Highly Experimental_! ⚠️ Try it, but don't rely on it (yet)". Its other TLS choices are OpenSSL, BoringSSL and s2n-tls, which are C libraries. And it brings its own server, worker and upgrade model, where the design wants the proxy to be a mode of the node agent's binary, run once per tenant per node ([ADR 0023](../adr/0023-networking.md), part 3). hyper, hyper-util and rustls are also what the Go gateway's standard-library pieces compare with most directly. Pingora was not built or measured here.

**The load generator.** [oha](https://github.com/hatoo/oha) v1.17.0, the release binary `oha-linux-amd64`, SHA-256 `85c6eb98066b8c8bd513b2dd96fafd8f9863249ea653606bae1ca2e3a75c43d2`. It reports the median, 99th and 99.9th percentile itself.

**The test app.** `rp-tool backend`, a hyper server of about 50 lines in this folder: plain HTTP/1.1, the body `ok\n` for any request, an echo after a WebSocket handshake. Both proxies forward to it at `127.0.0.1:9000`.

**The node agent's stand-in.** `rp-tool feed` listens on a Unix socket and writes the gateway's snapshot, one JSON line with the whole state, on connect and at every change, as `internal/agent/gateway/feed_linux.go` does. Both proxies dial it. The snapshot has one gateway on `127.0.0.1` with four routes and three ECDSA P-256 certificates under one test root: `a.test`, `b.test`, and `*.w.test` with no names given, so the names come from the certificate. A second snapshot adds a route and replaces `b.test`'s certificate. A route change in this note is the feed sending the other snapshot, so every change adds or removes a route and replaces a certificate.

**Commands.**

- Throughput: `oha --no-tui -z 10s -c 64 --http-version 1.1 --cacert ca.pem --connect-to a.test:8443:127.0.0.1:8443 --output-format json https://a.test:8443/`, and for HTTP/2 `-c 8 -p 8 --http2` (8 connections with 8 streams each).
- Latency at a set rate: the same with `-z 8s -q 5000 --latency-correction`.
- Open connections: `rp-tool conns --n 10000` opens TLS connections 100 at a time, sends one request on each, reads the answer and keeps them. Resident memory is `VmRSS` from `/proc/<pid>/status`, 5 s after the last one opened.
- A new connection: `rp-tool ttfb --n 500` makes 500 connections one after another, each a full TLS 1.3 handshake with resumption off, and times from the TCP connect to the first byte of the response.
- CPU per request: the proxy's user and system time from `/proc/<pid>/stat` before and after a run, divided by the requests answered.

## What was built

`experiments/rust-proxy/src/main.rs` is 860 lines. The parts of the Go gateway it rebuilds, `proxy.go` and `snapshot.go`, are 925 lines. `scripts/check.sh` runs both from the same snapshot file and checks every row below that says yes twice, except the row of limits:

| Behaviour | Go gateway | Rust proxy |
|---|---|---|
| TLS with the certificate chosen by server name: exact, then the wildcard one label up; no name or no certificate fails the handshake | yes | yes |
| HTTP/1.1 and HTTP/2 by ALPN | yes | yes |
| Routes by host. The Go gateway has no path prefixes, so neither has this | yes | yes |
| Host differs from the server name: 421. Unknown host: 404. Port 80: 308 to HTTPS | yes | yes |
| `X-Forwarded-For`, `-Host`, `-Proto` set and the client's dropped; identity headers stripped in every spelling | yes | yes |
| A WebSocket upgrade is carried; any other upgrade, h2c and CONNECT are refused; a 101 is carried only with the handshake's own answer | yes | yes |
| A snapshot from the agent's socket, or from a file, applied without a restart; open connections and a WebSocket stay open across it | yes | yes |
| A certificate pair that does not load is skipped and the one held before is kept | yes | yes |
| A route a snapshot drops has its upgraded connections ended | yes | yes |
| SIGTERM: stop accepting, let requests in flight finish, exit after at most 5 s | yes | yes |
| The same limits: 64 KiB of headers, 10 s to send them, 3 s to connect to an instance, 60 s for its response headers, 16 idle connections kept to one instance | yes | yes by setting, but see "One timer" below; the independent check found a 70 KiB header served and 150 headers refused (see "Verification") |
| A separate idle timeout for client connections (120 s) | yes | **no**: hyper has one timer for both |
| Sign-in at the gateway (OIDC, the sealed cookie, the sign-in host) | yes, 1,491 lines | **not built**: a signed-in route answers 404 |
| A request to a route with no ready instance | 503 at once | 503 at once, or held with `--hold-ms` |

**The hold** is the one thing built that the Go gateway does not have: the proxy's half of the wake hold in [ADR 0023](../adr/0023-networking.md), part 2. With `--hold-ms N`, a request to a route whose instances are listed but not ready waits until a snapshot marks one ready or one of them accepts a TCP connection, for at most N ms. The held request then rides the very connection whose success ended the wait. It is about 30 lines. Nothing tells the node agent to wake the instance: the socket carries nothing from the gateway to the agent today, and that half is not built.

## Results

Three passes of `scripts/measure.sh`. Each pass starts each proxy fresh, twice: once for memory, once for load. One proxy runs at a time, on the same ports. A cell is the median with the lowest and highest of the three passes.

### Memory

| Resident memory | Go gateway | Rust proxy |
|---|---|---|
| Idle, 3 s after start, snapshot loaded | 18.9 MiB (18.9 to 19.0) | 6.2 MiB (6.1 to 6.3) |
| 1,000 open TLS connections, one request served on each | 62.1 MiB (61.0 to 63.0) | 31.3 MiB (31.0 to 31.4) |
| 10,000 open TLS connections | 412.3 MiB (407.9 to 437.6) | 236.9 MiB (236.6 to 237.5) |
| Per connection, from the two rows above and idle | 44 KiB, 40 KiB | 26 KiB, 24 KiB |
| 10 s after the 10,000 closed | 412.4 MiB (407.9 to 437.6) | 237.1 MiB (236.9 to 237.6) |
| After the load runs below | 25.0 MiB (24.4 to 25.1) | 13.3 MiB (13.3 to 13.4) |
| Highest during the load runs | 29.3 MiB (29.2 to 29.5) | 13.5 MiB (13.4 to 13.6) |
| Threads when idle | 7 | 6 |

- No connection failed to open and none was closed by either proxy while it was held.
- **Neither proxy gave memory back in the first minute after the connections closed. After three minutes the Go gateway had; the Rust proxy had not.** One run each, `scripts/extra.sh`:

  | Resident memory, 10,000 connections | While open | 10 s after the close | 60 s | 180 s |
  |---|---|---|---|---|
  | Go gateway | 433.3 MiB | 433.3 MiB | 433.3 MiB | 158.1 MiB |
  | Rust proxy, glibc's allocator as it comes | 232.1 MiB | 232.4 MiB | 232.4 MiB | 232.4 MiB |
  | Rust proxy, `MALLOC_ARENA_MAX=1` | 230.7 MiB | 231.0 MiB | 231.0 MiB | 230.9 MiB |
  | Rust proxy, `MALLOC_MMAP_THRESHOLD_=4096` | 289.7 MiB | 77.9 MiB | 77.9 MiB | not read |

  - Go's runtime returns unused memory to the kernel in the background. That is what the 180 s figure shows.
  - The Rust proxy frees every buffer when a connection closes. glibc's allocator keeps the freed memory for reuse and returns little of it. That is an inference from the last row: told to take every allocation of 4 KiB or more straight from the kernel, the same binary returned three quarters within 10 s. That setting cost 25% more memory while the connections were open, and its CPU cost was not measured.
  - So after a burst a long-lived Rust proxy holds its high-water mark unless its allocator is chosen or set for it. jemalloc and mimalloc were not tried.
- **Idle, most of the gap is the size of the prototype's binary.** One run, resident memory split as `/proc/<pid>/status` gives it:

  | Idle | Resident | Anonymous | File-backed |
  |---|---|---|---|
  | Go, the prototype's whole binary in its gateway mode | 18.8 MiB | 6.0 MiB | 12.8 MiB |
  | Go, the gateway package alone in a binary of its own | 7.3 MiB | 1.4 MiB | 6.0 MiB |
  | Rust proxy | 6.1 MiB | 0.5 MiB | 5.6 MiB |

  File-backed pages are the binary and its libraries. Copies of one binary on one machine share them, so the cost of one more idle copy is nearer the anonymous column. Whether a sandbox keeps that sharing was not measured.
- 24 KiB a connection is more than expected of Rust. Where it goes was not looked at: rustls's buffers, hyper's read buffer and the allocator's rounding are the candidates, which is an inference. No buffer size was tuned in either proxy.
- [ADR 0023](../adr/0023-networking.md) estimates the per-tenant proxy at about 35 MiB from figures published for Caddy, plus about 20 MiB for its sandbox. Measured here outside a sandbox, an idle proxy is 18.8 MiB as the ADR has it (the agent's own binary in a proxy mode), 7.3 MiB as a Go binary of its own, and 6.1 MiB in Rust. If nothing is shared between copies, 500 tenants on a node cost 9.2 GiB, 3.6 GiB and 3.0 GiB before the sandboxes. The larger saving is a small binary, in either language.

### Throughput and latency

64 requests in flight for 10 s: 64 connections over HTTP/1.1, 8 connections with 8 streams each over HTTP/2. The response is 3 bytes. The Go gateway in this table and the next is the gateway as the prototype has it, with no buffer pool on its reverse proxy. Against a Go gateway with one, the independent check measured CPU per request of 114 µs over HTTP/1.1 and 131 µs over HTTP/2, against Rust's 71 and 72 in the same run (one run; see "Verification"). Latency was not measured against it.

| At full load | Go gateway | Rust proxy |
|---|---|---|
| HTTP/1.1: requests a second | 17,046 (16,620 to 17,575) | 31,645 (31,329 to 32,145) |
| HTTP/1.1: median | 3.45 ms (3.33 to 3.47) | 1.91 ms (1.88 to 1.93) |
| HTTP/1.1: 99th percentile | 10.2 ms (10.0 to 11.2) | 4.36 ms (4.30 to 4.39) |
| HTTP/1.1: 99.9th percentile | 13.7 ms (13.2 to 15.9) | 5.60 ms (5.59 to 5.69) |
| HTTP/1.1: proxy CPU per request | 146 µs (141 to 146) | 71 µs (69 to 71) |
| HTTP/2: requests a second | 14,136 (13,885 to 14,674) | 33,541 (32,133 to 33,906) |
| HTTP/2: median | 4.20 ms (4.05 to 4.29) | 1.81 ms (1.78 to 1.88) |
| HTTP/2: 99th percentile | 11.4 ms (10.7 to 11.5) | 4.08 ms (4.01 to 4.30) |
| HTTP/2: 99.9th percentile | 14.7 ms (13.6 to 14.9) | 5.21 ms (5.21 to 5.58) |
| HTTP/2: proxy CPU per request | 176 µs (172 to 177) | 68 µs (68 to 70) |

At a set rate of 5,000 requests a second for 8 s, with the load generator's correction for requests it could not send on time:

| At 5,000 requests a second | Go gateway | Rust proxy |
|---|---|---|
| HTTP/1.1: median | 0.49 ms (0.48 to 0.50) | 0.38 ms (0.38 to 0.38) |
| HTTP/1.1: 99th percentile | 1.80 ms (1.66 to 2.21) | 0.71 ms (0.67 to 0.74) |
| HTTP/1.1: 99.9th percentile | 25.3 ms (18.0 to 27.7) | 14.4 ms (13.4 to 16.4) |
| HTTP/1.1: slowest | 43.5 ms (40.2 to 47.8) | 38.5 ms (37.4 to 43.0) |
| HTTP/2: median | 0.57 ms (0.56 to 0.57) | 0.42 ms (0.42 to 0.43) |
| HTTP/2: 99th percentile | 1.93 ms (1.92 to 1.98) | 0.78 ms (0.75 to 0.80) |
| HTTP/2: 99.9th percentile | 10.9 ms (10.8 to 11.3) | 6.8 ms (6.3 to 8.5) |
| HTTP/2: slowest | 13.5 ms (13.2 to 18.0) | 31.1 ms (7.8 to 32.4) |
| Proxy CPU per request, HTTP/1.1 and HTTP/2 | 198 µs, 216 µs | 98 µs, 111 µs |

Every request in every run was answered 200.

**Where the time goes, one run.** In one HTTP/1.1 run at full load the Go gateway spent about 90 µs a request in its own code and 50 µs in the kernel. The Rust proxy spent about 30 µs and 40 µs. The kernel's share is close; the difference is in user space. No profile was taken of either.

**Two settings the comparison leans on, one run each** (`scripts/pool.sh`).

- *Idle connections kept to an instance.* Both proxies keep at most 16, the Go gateway's setting. With 64 requests in flight both therefore keep opening new connections to the test app: in 10 s the Go gateway opened about 36,700 and the Rust proxy about 115,500. With the limit at 256 in both, neither opened more than 131:

| Limit 256, at full load | Go gateway alone | Rust proxy |
|---|---|---|
| HTTP/1.1: requests a second, CPU per request | 19,068, 125 µs | 49,346, 40 µs |
| HTTP/2: requests a second, CPU per request | 16,383, 150 µs | 57,294, 37 µs |

  So the limit of 16 was costing the Rust proxy more than the Go gateway, and the first table understates the gap. A limit of 16 is low for a gateway under load in either language.
- *Go's garbage collector.* The Go gateway's heap is small, so at the default setting the collector runs very often. With `GOGC=400` the gateway as built served 22,823 requests a second in place of 17,389, at 109 µs of CPU a request in place of 141, and its resident memory after the run was 39.2 MiB in place of 27.0. This is a setting, not a code change, and the gateway should have it or a memory limit set either way.
- *The reverse proxy's copy buffer,* found by the independent check and not by this spike. The Go gateway's `httputil.ReverseProxy` has no `BufferPool`, so it allocates a new 32 KiB buffer for every response it copies. With a six-line pool, one run of the check's own: 114 µs a request in place of 160 over HTTP/1.1 and 131 in place of 193 over HTTP/2, against Rust's 71 and 72; with `GOGC=400` as well, 99 and 115. Its memory cost was not measured. See "Verification".

### Route changes

At 5,000 requests a second over HTTP/1.1, 8 s:

| | Go gateway | Rust proxy |
|---|---|---|
| No change: 99th, 99.9th, slowest | 1.80 ms, 25.3 ms, 43.5 ms | 0.71 ms, 14.4 ms, 38.5 ms |
| One change at 4 s | 1.77 ms (1.69 to 2.01), 25.8 ms (19.1 to 26.9), 49.3 ms (46.0 to 56.1) | 0.73 ms (0.72 to 0.82), 13.8 ms (13.0 to 15.2), 37.9 ms (37.6 to 40.7) |
| 100 changes a second for the whole run | 1.85 ms (1.84 to 1.95), 22.9 ms (21.5 to 23.2), 47.0 ms (46.1 to 50.5) | 0.73 ms (0.68 to 0.73), 14.5 ms (13.9 to 16.4), 38.0 ms (37.6 to 41.8) |
| 100 changes a second, HTTP/2: 99th, 99.9th | 1.94 ms, 11.4 ms (no change: 1.93, 10.9) | 0.77 ms, 6.9 ms (no change: 0.78, 6.8) |
| Requests not answered 200 | 0 | 0 |
| CPU per request, no change and 100 changes a second | 198 µs, 204 µs | 98 µs, 104 µs |

- Neither proxy shows a route change in its latency. Both replace one pointer to a table that readers never lock.
- Both parse every certificate again on every snapshot. From the CPU per request with and without the changes, a change cost each proxy about 0.3 ms of CPU. That is an inference from two rates, not a direct measurement.
- `scripts/check.sh` holds a WebSocket open through a proxy while a route is added, a certificate is replaced and the route is removed. It stayed open in both.
- The feed sends the newest snapshot and a slow reader skips the ones between, as the agent's feed does. Both proxies logged all 1,602 loads in every pass, so neither fell behind at 100 a second.

### A new TLS connection

500 connections one after another, each a full TLS 1.3 handshake with an ECDSA P-256 certificate, one request, timed from the TCP connect to the first byte of the response.

| | Go gateway | Rust proxy |
|---|---|---|
| Median | 1.11 ms (1.11 to 1.14) | 0.93 ms (0.91 to 0.94) |
| 99th percentile | 1.70 ms (1.63 to 1.78) | 1.58 ms (1.24 to 2.07) |
| Slowest of the 500 | 30 to 31 ms | 58 to 63 ms |

The slowest is probably the first connection after start in each case. That was not recorded, so it is an inference.

### The stop and the hold

One run each, in `scripts/check.sh`.

- **Stop.** A request that takes 1 s is 0.3 s in when SIGTERM arrives. Both proxies refuse new connections from then, both finish the request with a 200, and both exit: Rust 708 ms after the signal, Go 1,077 ms. The Go server's `Shutdown` polls for idle connections on a timer, which accounts for the difference; that is read from its behaviour, not its source.
- **Hold.** A request to a route whose instance is listed and not listening waits. The instance started listening 1 s later and the request was answered 1,010 ms after it was sent. With no instance, the 503 came at 3,015 ms against the 3,000 ms limit. A client that gave up after 0.5 s was dropped from the count of held requests, over HTTP/1.1 and over HTTP/2: the count went to 1 and back to 0 (`scripts/extra.sh`).

### Binary size and build time

One run each on the same VM, `scripts/buildtime.sh`. Dependencies were downloaded first. The Go cold build starts from an empty build cache, so it compiles the standard library too. "The gateway alone" is a 10-line `main` that calls the prototype's gateway package and nothing else; it still holds sign-in, which the Rust proxy does not have.

| | Go 1.26.5 | Rust 1.100.1 |
|---|---|---|
| Cold build, optimised | 8.5 s the gateway alone; 22.3 s the whole prototype | 38.4 s |
| Cold build, unoptimised | Go has one mode | 21.8 s |
| After one changed line, optimised | 0.44 s the gateway alone; 1.4 s the whole prototype | 4.8 s |
| After one changed line, unoptimised | | 0.70 s |
| Type check only (`cargo check`) | | 14.2 s cold; 0.15 s after a touch |
| Binary, stripped | 7.5 MB the gateway alone; 22.5 MB the whole prototype | 6.5 MB |
| Packages compiled | the standard library and 23 packages outside it, for the gateway alone | 79 crates |
| Lines of source | 925 for the parts rebuilt; 2,569 for the gateway package; 55,920 for the prototype | 860 |

- The Rust cold build includes the C and assembly of `aws-lc-sys`.
- The optimised rebuild compiles the whole crate again, so it grows with the crate. At 860 lines it is already ten times Go's. What it is at the size of the prototype, and how far splitting into crates brings it down, was not measured.
- Day to day a Rust developer runs the type check (0.15 s) and the unoptimised build (0.7 s). Benchmarks and releases pay the optimised one.

## What one VM under nested virtualisation distorts

- **Requests a second are for the whole machine.** The load generator, the proxy and the test app share four CPUs. A proxy that uses less CPU leaves more for the other two, so the gap in requests a second is wider than the gap between the proxies alone. CPU per request does not have that problem and is the number to carry away.
- **Kernel time is inflated for both.** Nested virtualisation makes system calls, timers and wake-ups cost more. Both proxies are mostly system calls at this response size. On bare metal the kernel's share would shrink for both, which would make the user-space difference a larger part of the whole, not a smaller one. That is an inference.
- **The far tail is the machine's.** Both proxies show a 99.9th percentile of 7 to 25 ms beside a 99th under 2 ms, at a sixth of full load. That is vCPU scheduling. Differences between the two at the 99.9th percentile and at the slowest request should not be read as differences between the proxies.
- **Loopback has no network.** There is no NIC, no round trip and no loss. Time to first byte is CPU time for the handshake and nothing else.
- **Memory is not distorted,** except that both allocators size themselves by the number of CPUs.
- **Build times** are from four virtual CPUs and a virtual disk. The ratio should hold elsewhere; the seconds will not.

## What was easy

- **A certificate by server name that can be replaced under load is 15 lines.** rustls asks a [`ResolvesServerCert`](https://docs.rs/rustls/0.23.48/rustls/server/trait.ResolvesServerCert.html) for a certificate at each handshake. The one here reads the current table through an `ArcSwap` and returns a shared pointer. A snapshot builds a new table and stores it with one atomic write. Listeners, the TLS configuration and open connections are never touched. Go's `GetCertificate` with an `atomic.Pointer` is the same shape and the same length.
- **HTTP/1.1 and HTTP/2 on one port is one builder.** `hyper_util::server::conn::auto::Builder` reads the first bytes and serves either. Upgrades are one method name longer (`serve_connection_with_upgrades`).
- **Graceful stop exists as a helper.** `hyper_util::server::graceful::GracefulShutdown` wraps each connection; `shutdown()` tells every one to finish its request and resolves when all are gone. A `tokio::time::timeout` around it is the deadline.
- **The hold was short, and a client that gives up is handled without code.** When a held client disconnects, hyper drops the request's future and the hold stops there. Over HTTP/1.1 and over HTTP/2 the count of held requests went to 1 and back to 0 when the client left. The log was read 0.6 s later, so how soon was not timed. In Go the same needs the request's context threaded through every wait.
- **It worked when it compiled.** The first build failed on one missing Cargo feature. The second build passed all 17 checks it shares with the Go gateway on its first run, and the hold's five with them. One design mistake, the shutdown handle below, was caught by reading before anything ran. The library probes went the same way: one missing argument, then all four worked.

## What was hard

- **There is no reverse proxy to call.** Go's `httputil.ReverseProxy` removes hop-by-hop headers, sets `X-Forwarded-*`, rewrites the request for the instance, carries a 101 and pipes the upgraded connection, and has had years of fixes for request smuggling. hyper gives a server and a client and nothing between. Here that part is about 130 lines written by hand (`strip_hop`, `forward`, the upgrade pipe), and it is the code in this proxy most likely to hold a security defect. Pingora's proxy crate would supply it, at the costs above. Inference: this is the largest single difference for a gateway, and it is a difference in the libraries, not the language.
- **One timer where Go has two.** hyper's server has [`header_read_timeout`](https://docs.rs/hyper/1.13.1/hyper/server/conn/http1/struct.Builder.html#method.header_read_timeout): "Set a timeout for reading client request headers. If a client does not transmit the entire header within this time, the connection is closed." The same timer runs while a keep-alive connection waits for its next request. The Go gateway has `ReadHeaderTimeout` of 10 s against slow headers and `IdleTimeout` of 120 s for keep-alive. Given the Go gateway's 10 s, the Rust proxy closed 200 of 200 idle keep-alive connections within 15 s; the Go gateway closed none (`scripts/extra.sh`, one run). A proxy that wants both limits wraps the connection in its own idle timer. That is not built here; the memory runs used `--header-timeout-s 120`.
- **Ownership decides the design in three places.**
  - A request is moved into the client when it is sent. If the connect fails, the request and its body are gone, so "try, and on connection refused wait and try again" cannot be written. The hold therefore connects first and sends on the connection it made, through hyper's low-level client, outside the pool.
  - `GracefulShutdown::shutdown(self)` takes the value. The accept loops start whenever a snapshot names a new address, so they need it too. It ended up as `Arc<Mutex<Option<GracefulShutdown>>>`: the stop takes it out, and an accept after that finds `None`. The first version shared it in an `Arc` and waited for the count to reach one, which would never have happened while the feed task lived: a stop that hangs, found by reading and not by the compiler.
  - The client's half of an upgrade (`hyper::upgrade::on(&mut req)`) must be taken before the request is given to the client, and resolves only after the handler has returned the 101. Awaiting it in the handler waits for ever. The pipe is a spawned task.
- **Defaults Go sets and Rust does not.** Each is one line once known, and each is a wrong number in a benchmark until then:
  - `TCP_NODELAY` is on for every Go TCP connection. tokio leaves it off: set on accept and on the client's connector.
  - Go's server backs off by itself when `accept` fails for lack of file descriptors. A tokio accept loop that only `continue`s spins a CPU.
  - Go raises the soft limit on open files to the hard limit at start. A Rust program keeps what it was given. Started with a soft limit of 1,024, the Go gateway showed 1,048,575 in `/proc/<pid>/limits` and the Rust proxy 1,024, which is 1,024 connections less the ones to instances.
  - Go's scheduler preempts. Parsing certificates on a tokio worker stalls every connection on that worker, so `build` runs under `spawn_blocking`.
- **Go's JSON and serde disagree on an empty list.** Go writes a nil slice as `null`. serde refuses `null` for a `Vec`: "invalid type: null, expected a sequence". Every list in the snapshot needed `#[serde(default, deserialize_with = "nullable")]`. A rewrite that keeps the node protocol's JSON meets this on every message.
- **rustls does not show a certificate's fields.** The Go gateway logs each certificate's names, fingerprint and expiry, and takes the names from the certificate when the snapshot gives none. rustls has no public X.509 reader. The names came from `rustls-webpki` (`EndEntityCert::valid_dns_names`); the expiry would need a third crate such as `x509-parser`, and is not logged.
- **The build carries C.** `aws-lc-rs` is rustls's default and needs a C compiler; its README says "Consuming projects will need a C/C++ compiler to build" and "CMake is **never** required". The binary is not pure Rust and a cross-build needs a C cross toolchain. `ring` is the alternative provider, also with C and assembly. The Go gateway is `CGO_ENABLED=0`.

## Cancellation in async Rust

In async Rust any `await` can be the last line a function runs: when the future is dropped, nothing after that point happens. `tokio::select!` drops the branches that lose. Nothing here went wrong at run time, because each of these was designed around. Each is a place where the obvious code is wrong.

**A count that must come back down.** A held request ends in four ways: released, timed out, its route removed, or its client gone. The last one never reaches the line after the wait. So the count is a guard whose `Drop` runs in all four:

```rust
struct Holding<'a>(&'a AtomicUsize);
impl<'a> Holding<'a> {
    fn new(n: &'a AtomicUsize) -> Self { n.fetch_add(1, Ordering::Relaxed); Holding(n) }
}
impl Drop for Holding<'_> {
    fn drop(&mut self) { self.0.fetch_sub(1, Ordering::Relaxed); }
}

async fn hold(c: &ConnCtx, host: &str) -> Option<(Arc<Route>, Target)> {
    let _count = Holding::new(&c.st.holding);
    // ... every await below may be the last ...
}
```

With `holding.fetch_sub(1)` written after the loop instead, every client that gives up leaves the count one too high for ever. The same applies to anything a held request takes: a slot in a limit, a wake it asked for.

**A read that loses bytes when dropped.** The feed reads one line per snapshot. tokio's [`read_line`](https://docs.rs/tokio/1.54.1/tokio/io/trait.AsyncBufReadExt.html#method.read_line) says: "This method is not cancel safe. If the method is used as a branch in `tokio::select!` and another branch completes first, then some data may have been partially read, and this data is lost." `read_until`, used here for raw bytes, carries the same kind of state in its buffer argument. The natural loop, a `select!` over "next line" and "stop signal", would at some point drop half a snapshot and then parse the second half as a line. So the feed is one task with no `select!` around the read, and nothing ever stops it but the end of the process:

```rust
loop {
    let mut line = Vec::new();
    match (&mut r).take(MAX_LINE + 1).read_until(b'\n', &mut line).await {
        Ok(0) => break,
        Ok(_) if line.len() as u64 > MAX_LINE => break,
        Ok(_) => apply(&st, line, &mut listeners, &gs).await,
        Err(_) => break,
    }
}
```

By contrast `TcpListener::accept` is documented as [cancel safe](https://docs.rs/tokio/1.54.1/tokio/net/struct.TcpListener.html#method.accept), so the accept loop can race it against the stop. The compiler does not know which is which. Each `select!` branch is checked against the documentation by hand.

**A dropped request is a cancelled request.** A route that a snapshot removes must end its requests in flight. Here that is a `select!` between the response and the route's token:

```rust
let resp = tokio::select! {
    r = timeout(RESP_TIMEOUT, sent) => r,
    _ = rt.done.cancelled() => return refuse(StatusCode::BAD_GATEWAY, "bad gateway\n"),
};
```

Dropping `sent` drops the connection to the instance mid-request. That is what is wanted here. The same two lines around a request that must not be half done, such as a call that changes state at the instance, would be a defect, and they would look the same.

**Work that outlives its future.** `spawn_blocking` cannot be cancelled: dropping its handle leaves the closure running. `apply` awaits it and is never raced, so a table is never built and thrown away. `NetworkNamespace::add` in the netlink crate says the same of itself: "Dropping the returned future does not cancel creation." Any step with an effect outside the process needs this thought.

**A guard held across an await.** `ArcSwap::load()` returns a guard meant for short reads. The handlers clone the route out of it in one statement and let it go before the first `await`; the hold reloads the table on each turn of its loop. Nothing checks this.

**At the stop, tasks end where they stand.** When `main` returns, the runtime drops every task at its current `await`. WebSocket pipes are cut mid-stream, as Go's `Shutdown` also does ("Shutdown does not attempt to close nor wait for hijacked connections such as WebSockets", [net/http](https://pkg.go.dev/net/http#Server.Shutdown)). `GracefulShutdown` tracks requests only.

What Go does instead: nothing is cancelled unless the code checks a context. The cost there is the opposite one, a goroutine that never notices its client left. The Go gateway has that code in `forward`, a goroutine per request that waits for the route's channel or the request's end.

## The rest of the networking work: a library survey

This part is reading and four small probes, not a build. The first thing the reading shows is about the Go side: **the prototype's node agent uses no Go library for nftables or netlink.** It runs the `nft` and `ip` binaries (`internal/agent/netns/rules.go`, `netns.go`). WireGuard is not in the first build; the network spike configured it with `wgctrl`. DNS is `miekg/dns` and ACME is `mholt/acmez` with `libdns` providers. So for two of the five jobs the fallback in Rust is exactly what the prototype does today, and costs nothing to carry over.

Facts in the table are from crates.io and the projects' repositories on 2026-12-10: the newest version and its date, the count of crates on crates.io that depend on it, and its licence. `probes/` holds the four probes; `scripts/probes.sh` ran each as root, checked the result with `ip`, `dig` and `nft`, and removed it. Each probe compiled and worked on its first run, after one argument was added to one call.

| Job | The prototype today | Rust crate | Facts | Tried or read | What is missing |
|---|---|---|---|---|---|
| nftables rules | text piped to `nft -f -` | [`nftables`](https://crates.io/crates/nftables) 0.6.3 | MIT OR Apache-2.0. Last release 2025-08-15. 9 dependents, among them `netavark`. Typed values for nft's JSON; it runs `nft -j -f -`. Its README: "Linux nftables v0.9.3 or newer is required at runtime". | **Tried.** A table, a set of `ipv6_addr . inet_service`, a chain on the output hook and the rule `ip6 daddr . tcp dport @gateway accept`, built as values and applied. `nft list` showed it as written. 50 lines for what is 5 lines of text. | A mature netlink crate with a permissive licence. [`rustables`](https://crates.io/crates/rustables) 0.9.0 speaks netlink and is GPL-3.0-or-later. [`nftnl`](https://crates.io/crates/nftnl) 0.9.4 binds the C library libnftnl. Permissively licensed ones exist: [`nlink`](https://crates.io/crates/nlink) 0.33.0 and [`netlink-bindings`](https://crates.io/crates/netlink-bindings) 0.3.5 (both MIT OR Apache-2.0), and several smaller ones. All are under a year old with at most two dependents, and none was tried. Fallback: keep piping text to `nft`, as now. |
| Links, addresses, routes, namespaces | the `ip` binary | [`rtnetlink`](https://crates.io/crates/rtnetlink) 0.24.0 | MIT. 39 releases since 2018. 0.24.0 was released on 2026-11-04; the release on 2026-12-07 is `1.0.0-rc1`, a candidate for 1.0, so the stable line is still 0.x. 86 dependents, among them `if-watch` and `iroh-net`. 26 open issues, and 6 open pull requests. | **Tried.** What `netns.go` does at node setup and for one instance: a dummy link, up; `addr replace <a>/128 nodad`; a namespace; a veth pair with one end moved into it; `route replace <a>/128 dev <veth> src <node>`. All present afterwards under `ip`. | `nodad` has no method: the flag is pushed into the message by hand. `ip` creates a veth with its peer already in a namespace in one message; the builder cannot, so it is two. There is no call that opens a netlink connection inside a namespace (for `ip -n NS ...`): a thread must `setns`, open the socket and hand it over with `from_socket`. That last one was read, not tried. |
| WireGuard configuration | none in the first build; `wgctrl` in the network spike | [`defguard_wireguard_rs`](https://crates.io/crates/defguard_wireguard_rs) 0.12.7 | Apache-2.0. 39 releases since 2023, the newest on 2026-12-04. 8 dependents. Blocking calls, not async. | **Tried.** A kernel device, a private key and port, a peer with an endpoint and one /128, then a second /128 on that peer, read back: two allowed addresses. | The spike's route push adds one /128 to a peer and leaves the rest (`UpdateOnly`, no replace). This crate always sets `ReplaceAllowedIps` (`src/peer.rs`), so every pushed route sends the peer's whole list again. [`wireguard-control`](https://crates.io/crates/wireguard-control) 2.0.0 is LGPL-2.1-or-later and its 4 dependents are all its own project. [`wireguard-uapi`](https://crates.io/crates/wireguard-uapi) 3.0.1 was last released 2025-05-10. Fallback: [`netlink-packet-wireguard`](https://crates.io/crates/netlink-packet-wireguard) 0.5.1 (MIT) has the message types, `UpdateOnly` included; the socket handling around it is ours to write. Read, not tried. |
| DNS serving on the node | `miekg/dns` v1.1.72 | [`hickory-server`](https://crates.io/crates/hickory-server) 0.26.4 | MIT OR Apache-2.0. Newest release 2026-11-24, still 0.x. 31 dependents, among them `aardvark-dns`; its resolver crate has 582. 428 open issues on the repository. | **Tried.** What `outside.go` does: a resolver on UDP and TCP that answers A for a declared name, NOERROR with no answer for another type, NXDOMAIN for a name not declared. `dig` got each. The handler is 30 lines, close to the Go one. | Nothing for this job. The handler trait is generic over four iterator types and needs `async-trait`, and the project's changelog lists breaking changes to the handler's traits in several minor versions. The DNS client for record updates (RFC 2136, TSIG) was not looked at. |
| ACME with a DNS challenge | `mholt/acmez` v3 with `libdns` providers | [`instant-acme`](https://crates.io/crates/instant-acme) 0.8.6 | Apache-2.0. 26 releases since 2022, the newest on 2026-12-03. 90 dependents. 8 open issues. | **Read, not run.** Its documentation covers what `certificates.go` uses: an account, an order, the DNS-01 value (`key_authorization().dns_value()`), `set_ready`, polling, finalising with a CSR, and renewal information with `replaces` on a new order. | No equivalent of `libdns`: each DNS provider (the prototype has two) is written by hand against its API. No ACME server was run. |
| Holding a first connection (NFQUEUE), not built in Go either | none | [`nfq`](https://crates.io/crates/nfq) 0.2.6 | MIT OR Apache-2.0. 1 dependent. | **Not read.** Listed because [ADR 0023](../adr/0023-networking.md) needs it. | Unknown. Go's `florianl/go-nfqueue` is also small. |
| The mesh's key exchange (ML-KEM-1024, P-384, HKDF-SHA-384) | Go's standard library, in the network spike | `aws-lc-rs` 1.19.0, already in the proxy's tree | ISC AND (Apache-2.0 OR ISC). | **Read.** Its `kem` module has ML-KEM-1024. Not run. | Not known until built. |

**What the survey says.**

- **Nothing is missing outright.** Each job has a crate with a permissive licence that did the prototype's operation, or a fallback the prototype already uses.
- **The worst gap is WireGuard configuration.** The mesh pushes a route by adding one address to one peer. The only maintained, permissively licensed crate with a high-level API cannot say that. The choice is between resending a peer's whole list on every route change, taking an LGPL dependency into a statically linked binary, or writing the generic netlink exchange on the message types. In Go the library is `wgctrl`, which can say it, though its repository's last push was on 2024-12-31.
- **These crates are younger and less used than their Go counterparts.** `rtnetlink` has 86 dependents on crates.io and 196 stars; `vishvananda/netlink` has 3,331 stars. `hickory-dns` has 5,529 stars and 428 open issues; `miekg/dns` has 8,837 and 1. All the Rust ones here are 0.x on their stable lines and release breaking versions. Stars and counts are weak evidence; they are the facts that could be had in the time.
- **Going through a binary is the same in both languages.** Since the prototype already calls `nft` and `ip`, a rewrite loses nothing there by keeping to that, and gains nothing either.
- **The dependency tree is larger.** The four probes together pull in 205 crates. The proxy pulls in 79.

## What could not be verified

- **Sign-in at the gateway in Rust.** It is 1,491 of the Go gateway's lines: the OIDC code flow, ID token checks, sealed cookies, the bounds on code exchanges. It was not rebuilt and its crates were not surveyed. It is the larger half of the gateway, and where a mistake leaks a session.
- **The proxy inside a sandbox.** The design runs one proxy per tenant per node in a sandbox. Memory, start time and latency there were not measured for either.
- **Bare metal, a second machine for the load generator, a real network.** Not available here.
- **Anything but a 3-byte response to a GET.** No large bodies, uploads, streaming, slow clients, trailers, gRPC, HTTP/2 to instances, or more than one instance behind a route.
- **Why a connection costs the Rust proxy 24 KiB,** whether jemalloc or mimalloc gives memory back without the higher peak, what the allocator setting tried here costs in CPU, and what tuning does to either proxy.
- **Where the Go gateway's user time goes.** No profile was taken. A tuned Go gateway may be closer than the one measured; `GOGC` alone moved it 31%.
- **The hand-written proxy code against hostile input.** One short set of HTTP/1.1 probes by the independent check (see "Verification"); no HTTP/2 probes, no fuzzing, no review of the code by anyone but its author. `httputil.ReverseProxy` has had all three for years.
- **An idle timer beside hyper's header timer.** Described, not built.
- **Pingora.** Read, not built.
- **Long runs.** The longest run was 10 s of load. Nothing here would show a leak or slow growth.
- **The ACME crate against a server, the NFQUEUE crate at all, eBPF from Rust, the netlink connection inside a namespace, a WireGuard peer update written on the message types.**
- **The hold end to end.** The proxy waits and releases. Nothing asks the node agent to wake the instance.
- **Spread.** The main tables are three passes. The two-settings check, the builds, the stop, the hold, memory after the close and the idle split are one run each. The single runs of memory differ from the three-pass medians by up to 5%.
- **The control plane.** The store, the Raft log and SQLite are most of the prototype: the gateway package is 2,569 of 55,920 lines. This spike says nothing about them in Rust.

## What this means for a rewrite

**The evidence.** On the part of the system where Go's reputation is strongest, the Rust version was about the same size, passed the shared checks at their first run, and used half the CPU per request of the Go gateway as written, or about 60% of a Go gateway with a buffer pool (the independent check's figure, one run), and about 60% of the memory per open connection. Three things were worse: the build loop, the amount of proxy logic that had to be written and must now be owned, and memory held after a burst of connections on the default allocator. Two things were a wash: idle memory, once the Go gateway is a binary of its own, and, by reading and four probes rather than a build, the node's plumbing, where both languages end up calling `nft` and `ip` or using thin netlink libraries.

**Recommendation.** Do not rule Rust out on HTTP or networking grounds, and do not choose it on these grounds alone. For the gateway and the per-tenant proxy it uses less CPU: 55 to 65% of a Go gateway with the obvious buffer pool, one run of the independent check, and half of the Go gateway as the prototype has it. The 99th percentile was measured only against the Go gateway as written. On memory the case is weaker than expected. The cost paid per tenant per node is idle memory, and there a small Go binary is within a mebibyte or two of the Rust one. This is a finding for the data path only. It is not a recommendation to rewrite everything: the gateway is 5% of the prototype's code, this spike rebuilt the part of it without sign-in, and it looked at none of the store.

**Its limits.**

- It rests on one VM, one response size and three passes. The ratios, about 1.6 to 1.8 against a Go gateway with a buffer pool, are unlikely to reverse on better hardware, which is an inference.
- The Rust proxy does less than the Go gateway: no sign-in. A proxy with sign-in is perhaps twice the code, and the crates for it were not read.
- Rust's costs here are the kind that do not show in a benchmark. Cancellation mistakes compile. The proxy's header handling is ours. The build needs a C compiler. An optimised rebuild of 860 lines takes 4.8 s.
- The independent check's probes found four ways the Rust proxy departs from the Go gateway. It serves a request with two `Host` lines, where RFC 9112 asks for a 400 and the Go gateway gives one. It forwarded a 70 KiB header past its 64 KiB setting; 300 KiB was refused. It refuses a request with 150 headers, hyper's default limit being 100, which the Go gateway serves. And, read from hyper's builder and not run, it sets no idle timeout on HTTP/2 client connections. None was found to let a request be smuggled.
- The Go gateway has two of its own. It keeps the connection open after a request with both `Content-Length` and `Transfer-Encoding`, where RFC 9112 says the server must close it; the next request on it went through the gateway's checks and nothing was smuggled. And its reverse proxy has no buffer pool, which is what makes "half the CPU" a figure for the gateway as written rather than for Go.
- The design says the proxy "is the node agent's own binary in a proxy mode" and "the same Go proxy as the gateway" ([ADR 0023](../adr/0023-networking.md), part 3). The Rust proxy here is a separate binary that reads the agent's socket unchanged, so a mixed system, a Rust proxy beside a Go agent and control plane, is possible today. It would mean two toolchains and two sets of dependencies to keep patched. Whether that is better than one language everywhere is the owner's choice, and this spike only shows that it works.

**What further spikes would settle.**

1. **The store in Rust.** SQLite under a Raft log is most of the prototype and decides most of a rewrite. One spike: replay the prototype's log entries into a Rust store (C SQLite through `rusqlite`, a Raft crate) and run the store's conformance check against it. About the size of this spike, twice over.
2. **Sign-in in the Rust proxy.** Port the code flow, the token checks and the sealed cookie, and run `scripts/home-sign-in.sh` against it. This shows whether the JOSE and OIDC crates are in the state the HTTP ones are.
3. **Fifty proxies in sandboxes on one node,** in both languages: memory each, start time, and latency through one. This turns the per-tenant estimate in ADR 0023 into a measurement.
4. **The same measurement on bare metal with the load generator on another machine,** with a CPU profile of each proxy. An hour once the hardware exists.
5. **A WireGuard peer update on `netlink-packet-wireguard`,** adding one address to one peer. An hour or two; it closes the survey's worst gap or confirms it.

## What this means for the ADRs

- **[ADR 0023](../adr/0023-networking.md), consequences, the proxy's memory.** The 35 MiB per tenant per node is an estimate from Caddy's figures. Measured here, outside a sandbox and idle, the prototype's binary in its gateway mode is 18.8 MiB, of which 6.0 MiB is anonymous. The Go gateway as a binary of its own is 7.3 MiB with 1.4 MiB anonymous, and the Rust proxy 6.1 MiB with 0.5 MiB. With 10,000 open connections the first and the last are 412 MiB and 237 MiB.
- **ADR 0023, part 3, "the node agent's own binary in a proxy mode".** Against a proxy binary of its own, that choice costs about 11.5 MiB resident per tenant per node, or about 4.6 MiB if copies share the binary's pages. A separate small proxy binary gets most of the idle saving without a change of language.
- **ADR 0023, part 2, the proxy's hold.** Built in miniature in the Rust proxy: release on a snapshot that marks an instance ready, or on the instance accepting a connection, with a time limit. The agent's socket is one-way today, so the proxy has no way to ask for the wake. The design needs to say how the proxy tells the agent.
- **The gateway's limits.** A limit of 16 idle connections to an instance makes either proxy open a new connection for a fifth to two fifths of requests at 64 in flight. The Go gateway runs with the collector's default; `GOGC=400` or a memory limit is worth 31% on this machine, and a buffer pool for the reverse proxy is worth 30 to 50% more requests a second (the independent check, one run). That is a code finding for the Go gateway as it stands.
- No ADR names the language of a rewrite, and this note does not ask for one to.

## What remains on the machine

No process of this spike is running, and the probes removed their links, namespace and nftables table. What stays:

- Packages installed by `apt`: `build-essential`, `cmake`, `pkg-config`, `nghttp2-client`. `nghttp2-client` was not used, and the build did not use `cmake`: no CMake cache is in `target/`. `jq`, `dig` and `nft` were already there.
- The kernel modules `wireguard`, `dummy` and `veth`, loaded by the probes until the next boot.
- `~/.rustup` and `~/.cargo`: Rust 1.100.1 and the downloaded crates.
- `~/go-1.26.5`, and Go's module cache under `~/go`.
- `~/rp`: the sources, both `target/` directories, and `work/` with the two binaries under test, `oha`, the test certificates and keys, the snapshots, and every result file.

## How to rerun

```sh
export MICROVM_SSH=<ssh target of an amd64 Ubuntu 24.04 machine with sudo; it is changed, use a disposable one>
experiments/rust-proxy/scripts/sync.sh --go          # copy the sources; build the Go binary on the laptop and copy it
ssh "$MICROVM_SSH" 'cd rp && bash scripts/setup.sh'    # once: compilers, Rust 1.100.1, Go 1.26.5, oha v1.17.0, certificates, snapshots
ssh "$MICROVM_SSH" 'cd rp && . ~/.cargo/env && cargo build --release --locked'
ssh "$MICROVM_SSH" 'cd rp && bash scripts/check.sh'    # both proxies against the same checks, the hold, both stops; under a minute
ssh "$MICROVM_SSH" 'cd rp && bash scripts/measure.sh 3 && bash scripts/summary.sh'   # three passes, about 14 minutes
ssh "$MICROVM_SSH" 'cd rp && bash scripts/buildtime.sh'   # cold and one-line builds, both languages; about 4 minutes
ssh "$MICROVM_SSH" 'cd rp && bash scripts/pool.sh && bash scripts/extra.sh'   # the sensitivity check and the small probes
ssh "$MICROVM_SSH" 'cd rp/probes && . ~/.cargo/env && cargo build --release --locked && bash ../scripts/probes.sh'   # the library probes, as root
```

`rust-proxy` takes `--socket PATH` or `--snapshot FILE`, `--https` and `--http` ports, `--hold-ms`, `--header-timeout-s` and `--pool-idle`. `rp-tool` is the test app, the feed, and the three clients; its commands are at the top of `src/bin/rp-tool.rs`. Results land in `work/` on the machine, which is not in the repository.

Four things the commands above do not say:

- `sync.sh --go` builds the Go binary on the laptop, so the laptop needs Go 1.26.5.
- `measure.sh` appends to `work/results.tsv`, and `summary.sh` reads every line in it. A second run on the same machine mixes its passes with the first unless the file is moved aside first.
- `pool.sh` needs `work/gwonly` and `work/first-build/cmd/gwonly`, which only `buildtime.sh` makes. Run `buildtime.sh` first, as above.
- The `extra.log` kept on the spike's machine is older than the current `extra.sh`. It lacks the `MALLOC_MMAP_THRESHOLD_` row and the idle split, and its open-file probe ran under `ulimit -n 1024`, so it shows 1,024 for Go. This note's figures for those three came from a later run whose output was not kept. The independent check's rerun of the current script confirmed them.

## Verification

An independent check, by an agent that did not build the spike, reran it on the same VM from "How to rerun" alone. Three passes where the note used three; one run otherwise. Its own scripts are four files in `experiments/rust-proxy/verify/`:

- `cpu.sh` measures each proxy's CPU per request over a fixed count of requests, two ways: the ticks in `/proc/<pid>/stat`, as this note does, and perf's task-clock. It runs the prototype's binary, the gateway alone, the gateway alone with a buffer pool for its reverse proxy, and the Rust proxy, then the gateway alone and the Rust proxy again with the load generator, the test app and the proxy each on their own CPUs.
- `probes.sh` sends hostile and awkward HTTP/1.1 requests through both proxies, serving the same snapshot file.
- `rawclient.py` sends one such request over TLS and reports the status lines, the bytes received and when the server closed.
- `rawbackend.py` is a test app that records the raw bytes each proxy forwards to it.

**What it confirmed.**

- All 17 shared checks passed on both proxies, and so did the hold's five. The stop took 709 ms for Rust and 1,094 ms for Go; the hold released after 1,010 ms and refused at 3,013 ms.
- Every headline number came back inside the note's range, or outside it by under 0.5 MiB or 0.5 ms. Requests a second over HTTP/1.1: Go 17,095, Rust 32,077. Over HTTP/2: Go 14,413, Rust 33,648. CPU per request: Go 146 and 176 µs, Rust 70 and 68 µs. The 99th percentile at 5,000 a second: Go 1.89 ms, Rust 0.74 ms. Resident memory with 10,000 connections: Go 418.5 MiB, Rust 237.1 MiB. Idle: Go 18.9 MiB, Rust 6.3 MiB.
- Memory after the close: three minutes after 10,000 connections closed, Go had fallen from 429.7 MiB to 136.5 MiB, and Rust on glibc's allocator stayed at 231.9 MiB. With `MALLOC_MMAP_THRESHOLD_=4096`, Rust peaked at 290.3 MiB and fell to 78.0 MiB. The idle split, the open-file limit and hyper's single timer came out as the note has them.
- **The way CPU per request is measured holds.** Over a fixed 200,000 requests, perf's task-clock for the process agreed with the ticks in `/proc/<pid>/stat` within 2%. With the load generator, the test app and the proxy each on their own CPUs, the gap widened slightly (Rust 54 µs, Go 137 µs), so sharing the CPUs does not favour Rust.
- **The prototype's larger binary costs no CPU per request:** 162 µs against 160 µs for the gateway alone, one run. Its cost is idle memory only.
- WireGuard: `defguard_wireguard_rs` 0.12.7 sets `ReplaceAllowedIps` on every peer it configures, with no condition (`src/peer.rs`), and its netlink module is private to the crate.

**What it found unfair to Go.**

- **The Go gateway's reverse proxy allocates a new 32 KiB buffer for every response it copies,** because `httputil.ReverseProxy` does that when no `BufferPool` is set (Go 1.26.5, `reverseproxy.go`). At 17,000 requests a second that is about 550 MB a second of garbage, which is why `GOGC` moved the gateway by 31%. A pool is six lines, and Caddy and Traefik ship one. With it, one run: the gateway alone used 114 µs a request over HTTP/1.1 and 131 µs over HTTP/2, in place of 160 and 193; with `GOGC=400` as well, 99 and 115. Rust used 71 and 72. **Against that baseline the Rust proxy uses about 60% of Go's CPU per request, not half,** or about 70% if the collector is set as well. The latency and memory runs were not repeated against it.
- Smaller differences, not measured, mostly lean the same way. Go's reverse proxy clones each request and its headers, and the gateway starts a goroutine per request to watch the route. hyper's pool opened three times as many connections to the test app as Go's (the note found this). Go negotiates AES-128-GCM where rustls follows the client to AES-256-GCM, and rustls sends two session tickets per connection to Go's one. The Rust build has no LTO and glibc's allocator, which favours Go.

**What it found in the hand-written proxy.**

- A request with two `Host` lines is served by the Rust proxy, which forwards one `Host` with the checked name. The Go gateway answers 400, as RFC 9112 requires.
- A 70 KiB header passed the Rust proxy's 64 KiB setting (hyper's `max_buf_size`) and reached the app; 300 KiB was refused. The Go gateway refused 70 KiB with a 431. hyper's default of at most 100 headers refused a request with 150, which the Go gateway served.
- A request with both `Content-Length` and `Transfer-Encoding` reached the app from both proxies with `Transfer-Encoding: chunked` alone; nothing was smuggled. The Rust proxy closed the connection after answering, as RFC 9112 requires. The Go gateway kept it open and served the next request on it through its own checks.
- A slow client was cut off at 10 s by both. An upgrade the app answered with 200 was passed through by both, and a 101 with the wrong answer got a 502 from both.
- The Rust proxy sets no idle timeout on HTTP/2 client connections; the Go gateway's 120 s applies to both versions. This was read from hyper's builder, not run.

**What it could not reproduce or found wrong in the survey.**

- **There are permissively licensed netlink crates for nftables:** `nlink` 0.33.0 (MIT OR Apache-2.0; "nftables tables/chains/rules/NAT/match expressions, named sets … via `Transaction`"), `netlink-bindings` 0.3.5 (MIT OR Apache-2.0, with an `nftables` family generated from the kernel's specifications), and smaller ones. All are under a year old with at most two dependents, and none was tried. What holds is that none is mature.
- rtnetlink 0.24.0 was released on 2026-11-04; the release on 2026-12-07 is `1.0.0-rc1`. GitHub's 32 open issues include 6 pull requests. The licence, 39 releases, 86 dependents and the three gaps were confirmed in the source.

**Not checked:** build times, the library probes, the 256-connection setting, the buffer pool's cost in memory, HTTP/2 attacks, fuzzing, Pingora and the ACME, DNS and NFQUEUE rows.

**Read against this.** The note above now carries these corrections. "Half the CPU per request" is given as true of the Go gateway as written, with about 60% against a Go gateway with a buffer pool, one run. The 17 checks are said to pass on both, not to cover the inputs above. The nftables row says there is no mature permissively licensed netlink crate, rather than none. The direction of every finding stands: the Rust proxy used less CPU and less memory per connection, and gave back less after a burst.
