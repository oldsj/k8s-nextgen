# Node link: the cluster's authority, and TLS for the node's session and the API

This track gives the cluster its own authority. Every node session and API call that leaves the control plane's machine then runs on TLS 1.3, using only the baseline's key exchange.
The authority's P-384 key is derived from the secrets root key. It is made with the cluster, survives a restore, and adds no state.
A node pins the authority's fingerprint from its join command. Its proof in the hello is bound to the TLS connection (protocol version 10), so only the real control plane can send S0110.
A node's token can bring a new key only if the token was added after the recorded key was last seen. A stolen token without the key therefore cannot take a node over.
The command-line tool uses the same pin. Plain HTTP stays, on loopback only. The control plane refuses to listen without TLS anywhere else, and that refusal lands first.
Left out: workload identity, the mesh, certificates for node keys, issued credentials, short-lived single-use joining and adoption, ML-DSA, and binding a person's token to a key.
No stored kind or field changes. Nothing in `internal/store`, `internal/entry`, `internal/kinds` or `internal/admission` changes. No file beside the store holds state.

## Where things stand

These facts are read from the code on 9 December.

- `cmd/nextgen/server.go` calls `net.Listen("tcp", *listen)` (default `127.0.0.1:0`). One plain `http.Server` serves both the API and the node route. Nothing refuses an address beyond loopback.
- `internal/nodeproto/conn.go` `Dial` refuses every scheme but `http` ("no TLS in stage 2"). `internal/api/client.go` and `internal/cli/cli.go` speak `http://` only.
- The node's proof (`internal/nodeproto/key.go`, `ProofMessage`) signs the server's challenge (header `Nextgen-Nonce`), the node, the incarnation, the run and the key with the node key, using P-384 and SHA-384. Nothing ties it to a connection.
- In `internal/session/serve.go` `open()`, a second agent with a new key is refused S0101 until the live session expires. After that it takes over, and its key is recorded. Any holder of the node's token can do this while the real agent is away. Stage 2 step 5 ("A replaced agent after a restart") tests this path with the same token.
- Today these cross in the clear: the node's token (an `Authorization` header), secret values and sign-in secrets in `Assign`, certificate keys (`Certificates[].KeyPEM`), and every person's token on the API.
- The secrets root key already has derived keys: `ownershipKey` in `internal/secrets/file.go` (HKDF), and the backup manifest's MAC key (ADR 0029). Backups copy `server/secrets.sealed` and `tokens`, never the root key (`internal/restore/restore.go:259`).

## Decisions for the owner

Each is a recommendation. Overturning one changes the slices named.

1. **Where the authority's key lives.**
   - Options:
     - A. Derived from the root key. HKDF-SHA-384 runs under a label that names the algorithm ("nextgen cluster authority, ECDSA P-384, 1"), and the 48 bytes become a P-384 key through `ecdsa.ParseRawPrivateKey`. If the value is zero or not below the curve's order, it retries under the next counter.
     - B. A control-plane-own secret, made at first start and sealed in `secrets.sealed`. Its reserved name would sit outside the `tls-` prefix, for example `cluster-authority` reserved for `controller:certificates` in `internal/derive/signin.go`. The reason: `tls-authority` would collide with a domain named `authority` through `CertificateKeySecret`.
     - C. A file `DIR/authority.key`, added to the backup's file list.
   - Recommended: A.
     - It adds no state, and works before the store opens.
     - Restore needs no change: restore already asks for the same root key, so a restored control plane has the same authority.
     - It follows the two keys already derived from the root key.
   - Cost:
     - The authority changes only when the root key changes, and nothing rotates the root key today. A leaked authority key has no remedy short of a new root key: a new store, with every node re-joining under a new pin.
     - Losing the root key and its hand copy also loses the authority.
     - The store records nothing about the authority, so history and explain cannot show it. Only `nextgen authority` and the start log do.
     - Changing the authority without a new root key needs a generation number in the store. That is a field, scheduled after stage 3's first slice, not in this track.
   - Overturning:
     - B makes the authority visible in history, and it can rotate as a new version. It costs a bootstrap write before the API listens, and a reserved name.
     - C is not recommended: it is state beside the store, which a review has criticised.

2. **How a node first trusts the control plane.**
   - Options:
     - A. The join command carries the authority's fingerprint: `nextgen agent --server https://ADDR --authority sha256:HEX ...`. This is the same idea as kubeadm's `--discovery-token-ca-cert-hash`.
     - B. Trust on first use.
     - C. Put the pin inside the string `token add` prints.
   - Recommended: A. Afterwards, the agent uses the same pin from the same flag or from `NEXTGEN_AUTHORITY`, and stores nothing new.
   - Cost:
     - The person joining a node copies a second value from the control plane's machine (`nextgen authority --dir DIR`).
     - Whoever can change the agent's flags can point it elsewhere. That is root on the node, who can do anything there.
     - A node pinned to one cluster refuses a new cluster with another root key, and must be given the new pin.
   - Overturning:
     - B trusts whatever answers first over a network. That is when an impostor is easiest, and a trusted impostor can send S0110.
     - C changes what `token add` prints, and scripts take its last line.

3. **The pin's form.**
   - Options:
     - A. `sha256:` followed by the hex SHA-256 of the authority's SubjectPublicKeyInfo DER. This is the form `nodeproto.Fingerprint` already uses for node keys, and the form kubeadm uses.
     - B. `sha384:`.
   - Recommended: A: one function and one form.
   - Cost: a reader who applies ADR 0018's "SHA-384" literally will flag it. ADR 0018 says its concern is public-key algorithms, and it keeps image digests at sha256.

4. **How the control plane authenticates a node.**
   - Options:
     - A. Keep the proof in the hello and bind it to the TLS connection. The signed message gains the connection's exporter value (RFC 9266 `tls-exporter`: label `EXPORTER-Channel-Binding`, empty context, 32 bytes). This is protocol version 10.
     - B. Mutual TLS with a self-signed certificate for the node key, so the handshake's own signature is the proof.
     - C. A certificate from the authority for each node key, issued at join.
   - Recommended: A.
     - The challenge, the proof, `TellRemoved` and S0109 all stay.
     - A hello relayed from one TLS connection to another fails.
   - Cost:
     - A protocol version (10) and a new pin.
     - On the plain loopback link the binding is empty, so a hello there is bound to the challenge alone, as today.
   - Overturning:
     - B moves the proof into the handshake. The same listener serves the API, where people present no certificate, so it could only request one, not require it.
     - C needs a stored record of what was issued, and revocation on removal: a store change after stage 3's first slice. C is the hook the mesh needs (ADR 0024), and it comes with the mesh.

5. **The record cipher.**
   - The facts: Go does not let TLS 1.3 suites be configured. Between two Go peers with AES hardware, Go chooses TLS_AES_128_GCM_SHA256. ADR 0018 says AES-256-GCM.
   - Options:
     - A. Accept Go's choice, and add it to ADR 0018's exceptions.
     - B. Override Go's unexported suite lists through `go:linkname`.
     - C. Fork crypto/tls.
   - Recommended: A.
   - Cost:
     - Internal TLS traffic is AES-128-GCM, not the AES-256-GCM in ADR 0018's title.
     - The key exchange, which is what a recording attacker would break later, is unchanged.
     - The conformance check records the suite and fails on anything that is not a TLS 1.3 suite.
   - Overturning:
     - B is a few lines, but it changes every TLS 1.3 connection in the binary, including ACME, DNS APIs, OIDC and image pulls. Go keeps those symbols only because, in its own words, "widely used packages access it using linkname".
     - C is a fork to carry through every Go release.

6. **Plain HTTP.**
   - Options:
     - A. `--listen` stays plain, and is refused unless it is a literal loopback IP. TLS comes on a new `--listen-tls ADDR`, off unless given.
     - B. TLS replaces plain HTTP everywhere.
   - Recommended: A.
     - Every existing script, the home trial's unit and the local agent keep working unchanged.
     - Stage 3's scripts are untouched.
   - Cost:
     - Two listeners.
     - On the control plane's machine, a local user who binds the plain port while the control plane is down receives the next request a local client sends, its token included.
     - Root on the machine can read loopback traffic.
   - This is a shortcut, recorded in ADR 0014 when it lands.
   - Overturning to B means one listener and no plain HTTP at all. It costs a change to every script that builds `http://$(cat nextgen.addr)`, to the home trial's install (paused, and getting no new features), and merge conflicts with stage 3.

7. **What "no second node while a channel is in the clear" becomes.**
   - Options:
     - A. On a plain link, a node's session is accepted only from a loopback peer, meaning the same machine, and the number of nodes is not limited.
     - B. Refuse a second node name while the link is plain.
     - C. Refuse a second machine, by a machine identity in the hello.
   - Recommended: A.
     - The harm is crossing a network in the clear.
     - Stage 2 runs several fake nodes on one machine over plain HTTP, and B would break them for nothing.
     - The hello carries `boot`, not a machine identity, so C needs a schema change.
   - Cost: a port forward makes a remote node look local. An ssh forward is encrypted; a socat forward is not. Nothing tells the two apart.

8. **A stolen node token.**
   - Options:
     - A. A new key for a node whose record holds another key needs a token for that node added after the recorded key was last seen live. Otherwise the refusal is a new code, S0111. "Last seen" is held in memory, per node. It is set at the control plane's start, at each welcome with the recorded key, and when that key's session ends.
     - B. A key changes only through removal: `token remove`, `node remove`, then a new token.
     - C. Store on `node_session` the token that recorded the key.
   - Recommended: A.
     - It needs no store change.
     - It keeps the designed replacement path ("takes over only after that session expires", design.md, Nodes), which now needs a fresh token.
     - It composes with the restore lock-out: a lost node already needs a token added after the restore.
   - Cost:
     - A reinstalled machine needs a token added after its old agent was last seen.
     - After a restart of the control plane, a token added before the restart is refused for a new key, and another must be added.
     - A stolen token for a node that has never joined can still join it first.
     - The state is memory-only, so only the refusal and the log say why.
     - Token times are compared exactly as the restore lock-out compares them, and fail closed the same way. A tokens file written on a machine with another clock is not covered.
   - Overturning:
     - B is simplest, but it removes a designed path and changes stage 2 step 5's meaning.
     - C is a stored field, scheduled after stage 3's first slice.

9. **ML-DSA.**
   - Options:
     - A. ECDSA P-384 now. The derivation label names the algorithm, so a later ML-DSA-87 authority is a new label and a new pin. `--authority` accepts a comma-separated list now, so a move can pin both.
     - B. ML-DSA-87 now.
   - Recommended: A. ADR 0018's Open item stays open.
   - Cost: a later move needs every node and tool to take a second pin.
   - Overturning to B needs Go 1.27, whose release notes add `crypto/mldsa` and ML-DSA in TLS 1.3. The laptop's toolchain is 1.26.5 and `go.mod` says `go 1.26.0`. A toolchain move is outside this track.

10. **Where the second machine is, in N5.**
    - Options:
      - A. A network namespace with a veth pair on the trial VM.
      - B. Make a second test VM again.
    - Recommended: A. It keeps one test machine for this track and gives a real non-loopback address and route.
    - Cost: it is one kernel and one clock, so it tests no firewall or NAT between machines.

### Also assumed, for the owner to overturn

- **The fixed TLS name** is `control-plane.nextgen.invalid`. Clients verify that name and the pin, never the address they dialled. The leaf also names `127.0.0.1`, `::1`, and the TLS listen IP when it is specific, so curl works with `--cacert`.
- **The leaf certificate** has a fresh P-384 key at each start, held in memory only. It lives 7 days and is renewed in process at two-thirds of its life, through `GetCertificate`. There is no revocation.
- **Session tickets are off**, so every connection is a full handshake and goes through `VerifyConnection`.
- **HTTP/2 is off** on the TLS listener, because the node route hijacks the connection.
- **The authority certificate** is self-signed and made again at each start from the same key. Its subject carries the cluster identifier, `MaxPathLen` is 0, and it is signed with ECDSA and SHA-384. Clients pin the key, not the certificate.
- **Output files.** `DIR/authority.pem` (the certificate, no key) and `DIR/nextgen.tls-addr` are rewritten at each start and never read by the control plane. They are not state and not in backups.
- **New commands.**
  - `nextgen authority --dir DIR` prints the pin.
  - Hidden debug commands under `NEXTGEN_TEST_HOOKS=1`: `debug tap` (a TCP relay that records both directions), `debug tls` (a probe), and `debug bind` (the binding attack).
- **"Loopback"** means a literal loopback IP. `localhost` is refused.
- **The agent's behaviour.**
  - A failed verification is retried with the usual backoff and never deletes the key.
  - `https://` without a pin refuses to start.
  - `http://` to anything but loopback refuses to start.

## Protocol version 10

| | Version 9 | Version 10 |
|---|---|---|
| Transport | Plain HTTP | TLS 1.3 beyond loopback; plain HTTP on loopback |
| Proof message | Context, challenge, node, incarnation, run, key | The same, plus the TLS binding (32 bytes; empty on plain loopback), under a new context string |
| Refusals | S0101 to S0110 | Adds S0111: a new key needs a newer token |
| Upgrade token, path, frames | `nextgen-node/1`, `/v1/node/connect` | Unchanged |

- `ProtocolMin` and `ProtocolMax` both become 10. Agents and control planes are built together; build-plan.md says stores and nodes are disposable until v0.1.0.
- Version 10 is not final until N3 lands, and no build outside this track depends on it before then.
- The hello gains no field. The control plane signs over its own view of the binding, so a proof made for another connection fails.

## Where it runs

- **The machine.** The trial VM over `STAGE4_SSH`, as root, under `/var/tmp/nextgen-node-link`. The script refuses to run where `/etc/nextgen/live` exists, as `stage4.sh` does. The binary is cross-built on the laptop with the repository's toolchain.
- **Never the laptop's test VM.** Stage 3 uses it.
- **The script.** `scripts/node-link.sh [STEP...]` has steps 0 to 5, one per slice; `all` runs them in order.
- **Isolation.** Each step makes its own store directories and root keys under its work directory and never touches `/etc/nextgen`.
- **Step 5's network.** It makes a network namespace `nl-peer` and a veth pair on a private range the script checks is unused. It deletes both on exit.

## Slices, in order

**Why this order.**

- **N0** first: it closes the gap ADR 0014 says nothing enforces, with no cryptography. It also builds the tap whose baseline proves the later "absent" checks are not vacuous.
- **N1** before N2 and N4, because both need it.
- **N2** before N4: the node's session carries secret values, certificate keys and S0110.
- **N3** after N2: over plain HTTP the token can be read off the wire, so binding the token to the key matters only once the wire is closed.
- **N5** lifts the refusal only when every channel beyond loopback is TLS.

**When a check does not pass in about an hour.**

1. The implementer stops. The worktree stays as it is.
2. The implementer writes "Build log: Nx" below: the failing assertion's exact output, what was tried, and what is suspected.
3. The implementer hands back.
4. The supervisor does not merge a slice whose check fails.
5. No assertion is weakened to pass. Each slice adds its own specific stop rule.

### N0. Refusals and the tap

**Files.**
- `cmd/nextgen/listen.go` (new): a literal loopback IP and port, or an error.
- `cmd/nextgen/server.go`: one call, before anything is opened.
- `internal/api/nodes.go` (`connect`): refuse when `r.TLS == nil` and the peer is not loopback.
- `internal/nodeproto/conn.go` and `internal/api/client.go`: refuse `http://` to anything but a loopback IP.
- `cmd/nextgen/debug_tap.go` (new, hidden).
- `scripts/node-link.sh` (new): the runner and step 0.

**The check (step 0).**
1. `server --listen` with each of `0.0.0.0:0`, `[::]:0`, the VM's own address and `localhost:0`:
   - exits non-zero within 5 s;
   - prints a line that names loopback and `--listen-tls`;
   - leaves the store directory absent.
2. `127.0.0.1:0` and `[::1]:0` start.
3. `nextgen agent --server http://<VM address>:P ...` and `nextgen --server http://<VM address>:P id` both exit non-zero. A `debug tap` listening on that address counts zero accepted connections.
4. The baseline, on loopback:
   - The real agent dials through the tap.
   - A secret is set with a random marker value, and a workload referencing it is placed on the node.
   - Once the workload has converged, the client-to-control-plane capture contains the node's token, and the other direction contains the marker.
- **Attack refused:** a listen address beyond loopback while the channel is plain.

**What could go wrong.**
- An install with a non-loopback `NEXTGEN_LISTEN` stops starting. The home trial's unit takes one.
- IPv4-mapped IPv6 forms.
- The tap changes timing.

**If it stops.** Record which assumption about where `--listen` is read was wrong.

### N1. The authority and the TLS listener

**Files.**
- `internal/secrets/file.go`: derive the authority's seed at load beside `ownershipKey`, exposed as `AuthoritySeed()` and never written.
- `internal/authority/` (new package):
  - the key from the seed;
  - the authority certificate;
  - issuing and renewing the leaf;
  - `ServerConfig()`;
  - `ClientConfig(pins)` with `VerifyConnection`.
- `cmd/nextgen/server_tls.go` (new), and a few lines in `server.go`:
  - `--listen-tls`;
  - a second `http.Server` with the same handler;
  - HTTP/2 off;
  - writing `authority.pem` and `nextgen.tls-addr`.
- `cmd/nextgen/authority.go` (new).
- `cmd/nextgen/debug_tls.go` (new, hidden): a probe with `--groups` and `--max-version`. It prints the version, group number, suite, leaf serial, the chain's algorithms and the fingerprint seen.
- `scripts/node-link.sh`: step 1.

**The configuration.**
- Server and client both set:
  - `MinVersion` and `MaxVersion` to TLS 1.3;
  - `CurvePreferences: []tls.CurveID{tls.SecP384r1MLKEM1024}`.
- The leaf sets `SupportedSignatureAlgorithms: [ECDSAWithP384AndSHA384]`.
- The server's `VerifyConnection` refuses any `CurveID` but 4589.
- The client sets `InsecureSkipVerify: true` only together with a `VerifyConnection` that:
  - requires TLS 1.3 and group 4589;
  - requires exactly two certificates;
  - requires the authority's SPKI fingerprint to be one of the pins;
  - requires the authority to be a CA with a P-384 key, signed with ECDSA and SHA-384;
  - verifies the leaf with `x509` against a pool holding only that authority, the fixed name and `ExtKeyUsageServerAuth`;
  - requires a P-384 leaf key and `ECDSAWithSHA384`.
- In TLS 1.3, Go lets a P-384 key sign only with `ecdsa_secp384r1_sha384`. Requiring a P-384 leaf therefore restricts the handshake's signature scheme, which `tls.Config` has no field for.
- Making the cluster: the root key is made by `secrets.Open` at the first start when neither file exists. The authority comes from the same load, and the first start prints the pin.

**The check (step 1).**
1. `nextgen authority --dir D` prints `sha256:` and 64 hex digits. Where `openssl` exists, it computes the same value from `authority.pem`; otherwise the step says it skipped this.
2. After a restart, the pin is the same. Another directory with another root key gives a different pin.
3. A backup and a restore into a new directory with the same root key (backup-drill's commands) give the same pin from the restored, held control plane.
4. `debug tls --server https://ADDR --authority PIN` prints exactly:
   - `version TLS1.3`
   - `group 4589`
   - `suite TLS_AES_128_GCM_SHA256` (decision 5; any other value fails and is recorded)
   - `leaf ecdsa-p384 ecdsa-with-SHA384`
   - the pin
5. Downgrades are refused. `--groups X25519`, `--groups X25519MLKEM768,CurveP384` and `--max-version 1.2` each fail with an alert and exit non-zero, and the control plane logs no request for them.
6. A probe with another cluster's pin fails, naming both fingerprints.
7. Renewal, with the test hook `--tls-leaf-life 30s`:
   - two probes 25 s apart print different leaf serials and the same authority;
   - a fresh probe after the first leaf's expiry succeeds.
8. `authority.pem` contains no `PRIVATE KEY`, and the root key file's hash is unchanged.
- **Attacks refused:** a downgraded connection, and a wrong pin.

**What could go wrong.**
- `GODEBUG=tlssecpmlkem=0` anywhere. Go 1.26 filters an explicit list by its defaults, so the handshake fails. It fails closed, but the message is confusing.
- `ParseRawPrivateKey` needs a 48-byte big-endian scalar.
- `x509.CreateCertificate`'s default signature algorithm: set it explicitly.

**If it stops.** If two Go 1.26.5 processes on the VM cannot complete a SecP384r1MLKEM1024 handshake, record the Go version, the GODEBUG setting and the error. Never widen `CurvePreferences` to make it pass.

### N2. The node's session over TLS

**Files.**
- `internal/nodeproto/conn.go`:
  - `Dial(ctx, server, token, opts)` dials https with `authority.ClientConfig`;
  - the connection keeps `ExportKeyingMaterial("EXPORTER-Channel-Binding", nil, 32)`;
  - `Accept` reads the binding from `r.TLS`.
- `internal/nodeproto/key.go`: `ProofMessage` adds the binding under a new context string.
- `internal/nodeproto/check.go`: version 10 and its pin.
- `internal/session/serve.go`: `VerifyProof` and `TellRemoved` take the control plane's own binding.
- `internal/agent/agent/agent.go` and `cmd/nextgen/agent.go`: `--authority` and `NEXTGEN_AUTHORITY`.
- The other dialers:
  - `cmd/nextgen/fake.go` and `cmd/nextgen/fake_run.go`;
  - `cmd/nextgen/debug_protocol.go`;
  - `internal/cli/test.go`;
  - `verify/attack/proto.go` and `verify/attack/common.go`.
- `cmd/nextgen/debug_bind.go` (new, hidden). With the node's key file, it:
  1. opens TLS connections A and B;
  2. signs B's challenge with A's binding;
  3. sends that on B.
- `scripts/node-link.sh`: step 2.

**The check (step 2).** The control plane runs with `--listen-tls 127.0.0.1:0`, and plain HTTP on loopback.
1. **The capture.** The real agent dials `https://` through the tap with the pin and is welcomed, and the secret-marker workload converges. Each capture direction:
   - holds more than 4 KiB;
   - starts with a TLS handshake record (bytes 0x16 0x03);
   - contains none of: the token, the marker, `PRIVATE KEY`, `nextgen-node`, `Authorization`.
2. **A wrong control plane.** The impostor is a second control plane with its own root key. The agent, given the first pin and pointed at the impostor:
   - logs at least 3 failures that name both fingerprints;
   - causes no request line in the impostor's log;
   - keeps its `key` and `incarnation` files unchanged (hashes compared before and after).

   So no S0110 can come from an impostor.
3. **A replayed hello.** `debug bind` gets S0109, and `nextgen node NAME --field key` and `--field incarnation` are unchanged.
4. **A downgrade on the node route.** `debug tls --groups X25519` to the TLS address fails.
5. **Removal over TLS.** Stage 4's removal assertions, now over TLS:
   - `token remove`, then `node remove`;
   - the agent prints `stopped`, exits 3, and its key and incarnation files are gone;
   - with a new token, it is welcomed with a new key.
6. **Restore, node kept.** The same agent with the same pin is welcomed by the restored control plane without re-joining.
7. **Restore, node lost.** The old token is refused (the existing lock-out). A token added afterwards, with a new key, is welcomed.
8. **The pins.** `go run ./cmd/nextgen debug protocol --check` passes.
- **Attacks refused:** a wrong control plane, a replayed hello, a downgrade, and a false removal.

**What could go wrong.**
- The exporter read through `r.TLS`, which is a copy of the connection state. Inference: it works, because the copy keeps its internal function.
- Hijacking a `*tls.Conn` with buffered bytes.
- Go's own warning: "After a Write has timed out, the TLS state is corrupt and all future writes will return the same error". The session must end on a write timeout, never retry it.

**If it stops.** If the binding fails, do not ship TLS without it unless the owner agrees. If the owner does, record it as a shortcut: the challenge still refuses a replayed hello, but a relay that holds a trusted certificate is not refused.

### N3. A node's token cannot bring a new key

**Files.**
- `internal/authz/authz.go`: `Added(hash)` reads the token line's time.
- `internal/session/serve.go`:
  - In `open()`'s takeover branch, require the token's time to be after the node's last-seen time, or refuse S0111. The message names `nextgen token add --file F --node NAME`.
  - Last-seen is held in memory, as decision 8 says.
- `internal/api/nodes.go`: pass the token's time.
- `internal/agent/agent/agent.go` and `cmd/nextgen/fake_run.go`: treat S0111 like S0101 (wait and retry). First confirm what an unknown code does today.
- `scripts/stage2.sh` step 5: C2 gets a token added after C1 is stopped.
- `scripts/node-link.sh`: step 3.

**The check (step 3).** This runs over TLS, with fake nodes.
1. **A stolen token without the key.**
   - Fake `nl-a` joins with token T1, then is stopped (SIGSTOP).
   - A second fake with T1 and a fresh key gets S0101 until the session expires, then S0111 on every try for three times the expiry. It is never welcomed.
   - `node nl-a --field key` keeps the first key's fingerprint throughout.
2. **A legitimate replacement.**
   - `token add --node nl-a` (T2).
   - The second fake with T2 is welcomed once the old session has expired, and the key field changes.
   - The first fake, resumed, gets S0102 and stops.
3. **After a restart.**
   - T3 is added, then the control plane restarts.
   - A third fake with T3 and a fresh key gets S0111.
   - With T4, added after the restart, it is welcomed.
4. `stage2.sh 5`, run on the trial VM, passes.

**What could go wrong.**
- A whole-second token time.
- The lost node's record after a restore. Either way, a token added after the restore is newer than the restart, so it passes.

**If it stops.** Decision 8 B is the fallback, for the owner to choose.

### N4. The command-line tool and the API over TLS

**Files.**
- `internal/api/client.go`:
  - `Dial(dir, server, token, pins)` uses `authority.ClientConfig` for https;
  - no HTTP/2 attempt;
  - never the system's roots.
- `internal/cli/cli.go` `connFlags`: `--authority` and `NEXTGEN_AUTHORITY`. This lands after stage 3 slice 2, which changes the same file.
- `scripts/node-link.sh`: step 4.

**The check (step 4).**
1. `nextgen --server https://TLSADDR --authority PIN --token T id` prints the owner, and `apply` and `view` work.
2. Through the tap, `secret set` of a marker leaves neither the token nor the marker in the capture.
3. Against the impostor, `id` fails naming both fingerprints, and the impostor logs no request, so the token was never sent.
4. `https://` without a pin exits non-zero, and the tap counts zero connections.
5. `--server http://<VM address>:P` is refused before any connection.
- **Attacks refused:** a wrong control plane, a missing pin, and plain HTTP beyond loopback.

**Not refused, and said so:**
- A stolen person's token works over TLS from anywhere that reaches the API, until it is removed. TLS does not bind it to a key.
- A token sent on the plain loopback listener can be replayed over TLS.
- A pin copied from an untrusted channel trusts the wrong control plane.

**If it stops.** Record what failed in "Build log: N4".

### N5. Lifting the refusal: a second machine

**Files.**
- `scripts/node-link.sh`: step 5.
- The document changes listed below, made by the supervisor.

**The check (step 5).** It must pass twice in a row, with the whole script both times.
1. The `nl-peer` namespace and its veth pair are up, and the control plane runs with `--listen-tls <veth address>:P`.
2. The real agent (`nl-1`) and a fake node inside the namespace (`nl-2`) are both welcomed over TLS, and `nextgen node` lists two joined nodes.
3. A secret-marker workload is placed on `nl-2`. A tap inside the namespace captures no token, no marker and no `PRIVATE KEY`.
4. From the namespace:
   - `http://<veth address>:P` gets "connection refused";
   - `fake run --server http://...` refuses to start.
5. Removing `nl-2` delivers S0110 over TLS.
6. No namespace, veth or process is left afterwards.

**What replaces the refusals.**
- Plain HTTP stays on loopback only.
- Beyond loopback, a node needs TLS with the pinned authority, a binding-bound proof and a key-bound token.

**If it stops.** If the namespace cannot be made on the VM, record it and see decision 10.

## Independent verification

**One pass, after N4.**
- About 45 minutes, by an agent that did not build the slices, working from this plan and the script alone, on the trial VM.
- Results go under "Verification log". Each finding is fixed or listed.

**What it attacks.**
- **Impostors:**
  - a control plane with another root key;
  - a self-signed leaf for the fixed name;
  - the real authority's certificate sent with a leaf signed by another key.
- **The chain:**
  - a leaf without ServerAuth;
  - chains of 1 and 3 certificates;
  - an expired leaf (test hook).
- **Relays:**
  - `debug bind`;
  - a relay that swaps two agents' connections.
- **Downgrades:**
  - X25519 only;
  - X25519MLKEM768 only;
  - TLS 1.2;
  - an openssl client where one exists.
- **A stolen node token:** after expiry, after a restart, and across a restore.
- **Others:**
  - a false S0110 from an impostor;
  - plain HTTP beyond loopback, both listening and dialling.
- **In the code:**
  - every `InsecureSkipVerify: true` has `internal/authority`'s `VerifyConnection`;
  - nothing reaching beyond loopback uses `http.DefaultTransport`;
  - nothing writes the seed or the authority's private key;
  - `authority.pem`'s mode and content.

**Other reviews.**
- N0 and N5 get a routine review only.
- The review against `docs/origin.md` runs at the check-in.

## Models

| Slice | Model |
|---|---|
| N0 | Opus, high |
| N1, N2, N3 (certificates and keys; a protocol between machines) | Fable, high. Before 14 December: Opus, xhigh, with a Fable verifier |
| N4 | Opus, high |
| N5 | Opus, medium |
| Verifier | Fable, high. Opus, xhigh before 14 December |

## What this does not do, and the hooks it leaves

- **Workload identity.**
  - It needs `internal/authority` to issue certificates for other keys under names apart from the control plane's.
  - Control-plane clients accept only the fixed name with ServerAuth, so a workload's certificate can never pass as the control plane.
  - Not built: issuance, a record of what was issued, revocation, or delivery.
- **The mesh (ADR 0023 and 0024).**
  - It needs a certificate from the authority for each node key (decision 4 C), with a stored record, and node-to-node authentication.
  - This track leaves the authority, the node key's fingerprint on `node_session`, and the exporter pattern.
  - ADR 0024's Open item asks for an exporter on a mutually authenticated connection. This track does not give mutual authentication between nodes.
- **Per-workload secret credentials (ADR 0029, issued credentials).** They need only encrypted delivery, which they now have beyond loopback. No hook is needed.
- **Also not here:**
  - adoption, and short-lived single-use joining;
  - binding a person's token to a key;
  - a route served from the cluster's authority, which needs a certificate that stays the same so people can install it;
  - a second control-plane member. Inference: members that share the root key share the authority.

## What the foundation needs changed

Nothing. There is:
- no change to `internal/store`, `internal/entry`, `internal/kinds` or `internal/admission`;
- no new stored kind or field;
- no state beside the store.

If decision 1 B or decision 8 C is chosen, its stored part is designed and scheduled after stage 3's first slice.

**Coordination with stage 3.** Both tracks touch:
- `cmd/nextgen/server.go`: this track adds a few lines; its new code is in new files.
- `internal/cli/cli.go`: N4 lands after stage 3 slice 2.
- `scripts/stage2.sh`: N3 changes step 5, around lines 522 to 547; stage 3 changes lines 772 to 799.

## What this means for the ADRs

- **ADR 0014.**
  - Replace "In the first build a node's session runs over plain HTTP ... is plain HTTP too" with: "Beyond loopback a node's session and the API run only over TLS 1.3 with the hybrid P-384 + ML-KEM-1024 exchange. The control plane's certificate chains to the cluster's authority, which a node pins from its join command, and the node's proof is bound to the TLS connection. Plain HTTP is served only on a loopback address. The control plane refuses to listen without TLS anywhere else, and clients refuse to dial plain HTTP beyond loopback. Cost: a local user who binds the plain port while the control plane is down receives what local clients send next, tokens included."
  - In the removal paragraph, replace "The link is plain HTTP, so whoever can answer for the server ... settled before a second node" with: "Beyond loopback only the holder of the cluster's authority can tell an agent it was removed. On the plain loopback link, root on the machine can."
  - Add: "A second agent with a new key takes over only with a token for the node added after the recorded key was last seen (S0111). The time is held in memory, so after a restart a token added before it is refused, and another is added. A stolen token for a node that has never joined still joins it."
  - Add to the restore paragraph: "A restored control plane has the same authority, derived from the root key, so a kept node reconnects without re-joining."
- **ADR 0018.**
  - Add an exception: "**TLS 1.3 record protection on Go endpoints**: the suite Go chooses, AES-128-GCM between Go peers with AES hardware. Go does not let TLS 1.3 suites be configured."
  - Change "restricts its signature schemes the same way" to: "accepts only a P-384 chain signed with ECDSA and SHA-384. In TLS 1.3 a P-384 key signs only with ecdsa_secp384r1_sha384."
  - Add: "The authority's key derivation names its algorithm, so ML-DSA-87 is a new label and a new pin."
  - The owner decides whether the title's "AES-256" stands.
- **ADR 0029.** Add: "The cluster's authority's key is derived from the root key, like the manifest's MAC key and the DNS ownership key. Losing the root key loses the authority, and every node re-joins under a new pin."
- **ADR 0022.** Add: "Beyond loopback the API is TLS only. A token is still a bearer token: whoever holds it can use it from anywhere that reaches the API, until it is removed."
- **ADR 0024 (Open).** Add: "The node link gives an exporter on a connection authenticated by the control plane's certificate and the node key's proof, not between nodes. Certificates for node keys, with a stored record, are still to be built."
- **design.md.**
  - Nodes: replace the plain-HTTP sentences as in ADR 0014, and add the new-key rule to "takes over only after that session expires".
  - Line 320: say a node's token is long-lived and bound to its key after the first join; single-use, short-lived credentials are not built.
  - Line 469: say the system's channels to nodes and tools are built, with the record-cipher exception.
  - Line 950: limit "a false removal" to the plain loopback link.
- **CONTEXT.md.** A proposed entry: "**Cluster authority**: the cluster's own certificate authority. Its key is derived from the secrets root key, and it signs the control plane's certificate, which nodes and tools pin. _Avoid_: CA, cluster CA, root CA."
- **build-plan.md, line 127.** Change "TLS on the node protocol and single-use join credentials" to "single-use, short-lived credentials for joining (the node-link track built TLS for the node's session and the API)".
- **stage4.md, decision 3.** Point to this plan.

## For the owner

- **Decisions to review first.** Decisions 1, 5, 6 and 8 set the direction. Decision 5 changes what ADR 0018 claims.
- **Before a build with N0 reaches the home trial machine,** check that its `NEXTGEN_LISTEN` is a literal loopback IP. Otherwise it stops starting. I could not see its value.
- **The root key.** Its hand copy now also keeps the cluster's authority.
- **The trial VM.** Step 5 makes a namespace and a veth pair on the trial VM and removes them. Nothing else on the machine changes.
- **Models.** N1 to N3 can wait for Fable on 14 December, or run on Opus xhigh with a Fable verifier.
- **The glossary.** Approve or reject the proposed glossary entry.

## Sources, inference and what I could not verify

**Go's crypto packages.** Read in the local Go 1.26.5 source unless a link says otherwise.

- `tls.Config.CurvePreferences`: "The order of the list is ignored, and key exchange mechanisms are chosen from this list using an internal preference order." ([pkg.go.dev/crypto/tls#Config](https://pkg.go.dev/crypto/tls#Config))
- `CipherSuites`: "Note that TLS 1.3 ciphersuites are not configurable." (same page)
- **The default TLS 1.3 suites and how a suite is chosen.**
  - `defaultCipherSuitesTLS13` is AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305, in that order.
  - Go's comment on these lists: "should be an internal detail, but widely used packages access it using linkname".
  - The server takes the first suite in that list that the client offered ([defaults.go](https://github.com/golang/go/blob/go1.26.5/src/crypto/tls/defaults.go), [handshake_server_tls13.go](https://github.com/golang/go/blob/go1.26.5/src/crypto/tls/handshake_server_tls13.go)).
  - The FIPS list still allows AES-128-GCM.
- **An explicit curve list filters the defaults** (`curvePreferences` in `common.go`). The defaults drop the hybrid under "tlssecpmlkem=0 restores the pre-Go 1.26 default."
- Go 1.27's release notes: "Post-quantum hybrid key exchanges can now be explicitly enabled in Config.CurvePreferences even if the `tlsmlkem=0` or `tlssecpmlkem=0` `GODEBUG` options are used." ([go.dev/doc/go1.27](https://go.dev/doc/go1.27))
- `VerifyConnection`: "This callback will run for all connections, including resumptions, regardless of InsecureSkipVerify or ClientAuth settings." Go's example: "Set InsecureSkipVerify to skip the default validation we are replacing. This will not disable VerifyConnection." ([example_test.go](https://github.com/golang/go/blob/go1.26.5/src/crypto/tls/example_test.go))
- **TLS 1.3 binds an ECDSA key's curve to its signature scheme.** For a P-384 key in TLS 1.3, `signatureSchemesForPublicKey` returns only `ECDSAWithP384AndSHA384`, and both handshake sides check it ([auth.go](https://github.com/golang/go/blob/go1.26.5/src/crypto/tls/auth.go)). RFC 8446 section 4.2.3 says the ECDSA schemes use "the corresponding curve as defined in ANSI X9.62 [ECDSA] and FIPS 186-4 [DSS]", and that "the old semantics did not constrain the signing curve" ([RFC 8446](https://www.rfc-editor.org/rfc/rfc8446.html)).
- `ExportKeyingMaterial`: "If the connection was set to allow renegotiation via Config.Renegotiation, or if the connections supports neither TLS 1.3 nor Extended Master Secret, this function will return an error." ([pkg.go.dev](https://pkg.go.dev/crypto/tls#ConnectionState.ExportKeyingMaterial))
- `tls.Conn`: "After a Write has timed out, the TLS state is corrupt and all future writes will return the same error."
- `ecdsa.GenerateKey`: "Since Go 1.26, a secure source of random bytes is always used, and the Reader is ignored unless GODEBUG=cryptocustomrand=1". This is why the derived key uses `ParseRawPrivateKey`, which "returns an error if the value is not reduced modulo the curve's order, or if it's zero" ([pkg.go.dev/crypto/ecdsa](https://pkg.go.dev/crypto/ecdsa)).
- `net/http`: the HTTP/1.x ResponseWriter supports "Hijacker, but HTTP/2 connections intentionally do not." ([pkg.go.dev/net/http#Hijacker](https://pkg.go.dev/net/http#Hijacker))
- **crypto/mldsa** is in Go 1.27, not in 1.26.5. Its documentation: "NewPrivateKey decodes an ML-DSA private key from the given seed", which "must be exactly PrivateKeySize bytes long" ([pkg.go.dev/crypto/mldsa](https://pkg.go.dev/crypto/mldsa), go1.27.5). The release notes: "crypto/tls now supports ML-DSA signatures in TLS 1.3, with the new MLDSA44, MLDSA65, and MLDSA87 SignatureScheme values."

**Standards and prior art.**
- **RFC 9266, `tls-exporter`.** The label is "EXPORTER-Channel-Binding", the context a zero-length string, the length 32 bytes. It is defined only for unique master secrets, which "is always true for TLS 1.3" ([RFC 9266](https://www.rfc-editor.org/rfc/rfc9266.html)).
- **RFC 10024** (August 2026), "Post-Quantum Traditional (PQ/T) Hybrid Key Agreement Mechanisms for TLS 1.3". It registers SecP384r1MLKEM1024 as "4589 (0x11ED)", with "Recommended: N" ([RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.html)).
- **kubeadm.** "The hash is calculated over the bytes of the Subject Public Key Info (SPKI) object (as in RFC7469)", and skipping it "weakens the kubeadm security model since other nodes can potentially impersonate the Kubernetes Control Plane" ([kubeadm join](https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-join/)).

**Inference, marked as such.**
- The exporter can be read through `r.TLS`.
- Members of a future control plane that share the root key share the authority.
- A certificate made again from the same key and subject reads as the same anchor. This matters only for routes later.

**What I could not verify.**
- **In the code:**
  - whether the protocol pin covers the proof's context string or the refusal codes;
  - what the agent does with an unknown refusal code;
  - whether a lost node's record is in state `removed` after a restore.
- **On the machines:**
  - the trial VM's openssl version, and whether it can offer the hybrid;
  - the home trial's `NEXTGEN_LISTEN`;
  - the handshake's cost on the trial VM's 2 vCPUs, which was not measured.

## Build logs

Build log: N0, N1, N2, N3, N4, N5. Verification log. (Empty until written by the implementers and the verifier.)

### Critical files for implementation

- experiments/first-build/internal/nodeproto/conn.go
- experiments/first-build/internal/session/serve.go
- experiments/first-build/internal/secrets/file.go
- experiments/first-build/cmd/nextgen/server.go
- experiments/first-build/internal/api/client.go

### Build log: N0

**Result.** `scripts/node-link.sh 0` passes on the trial VM (x86_64, runsc release-20261130.0), with the binary cross-built by Go 1.26.5. `go vet ./cmd/... ./internal/...` is clean. `debug protocol --check` prints `ok sha256:7fa0c5f3...` before and after: the node protocol is unchanged.

**What the run showed.**
- `server --listen` with `0.0.0.0:0`, `[::]:0`, the VM's own address and `localhost:0` exits 1 within 13 to 16 ms. The line names loopback and `--listen-tls`. No store directory, root key or lock file is made.
- `[::1]:0` and `127.0.0.1:0` start and answer `status`.
- The agent and `status --server`, each given `http://<VM address>:P`, exit 1 with a line that names loopback. A tap on that address counted 0 connections. A plain TCP connect to the same tap was then counted (1), so the zero is not a tap that counts nothing.
- The baseline: the real agent dialled through a tap on loopback (1 connection). A workload with a secret converged. The agent-to-control-plane capture (6035 bytes) holds the node's token. The other direction (2158 bytes) holds the secret's marker, as base64 inside the JSON.

**What was built.**
- `cmd/nextgen/listen.go`: `--listen` must parse with `netip.ParseAddrPort`, and its address, unmapped, must be loopback. The check runs in `server.go` straight after the `--dir` check, before the store, the root key or the lock is touched. `[::ffff:127.0.0.1]:0` is accepted and listens on 127.0.0.1 (checked on the laptop).
- `internal/nodeproto/conn.go`: `CheckServer` and `LoopbackIP`. `Dial` refuses anything but `http://` to a literal loopback IP.
- `internal/api/client.go`: `Dial` refuses the same.
- `internal/api/nodes.go` (`connect`): a session upgrade that has no TLS, from a peer that is not loopback, gets 403 with `error[A0104]`.
- `cmd/nextgen/debug_tap.go`: hidden, and refused without `NEXTGEN_TEST_HOOKS=1`.
- `scripts/node-link.sh`: the runner and step 0.

**Departures from the plan.**
1. **Step 0.3 runs `nextgen status --server http://ADDR:P`**, not `nextgen --server http://ADDR:P id`. `id` prints a new identity and dials nothing. A flag before the mode is refused as "no mode". The plan's command would pass without testing the refusal.
2. **`cmd/nextgen/agent.go` is changed,** though the plan does not list it. The agent logs a failed `Dial` and retries it for ever (`internal/agent/agent/agent.go`, `connect`). With only `conn.go`'s refusal it would never exit. It now checks `--server` at start, after the required flags and before the root check, and exits 1.
3. **`fake run` checks `--server` at start too** (`fake_run.go`). The plan did not ask for it. N5's check will need it.
4. **`api.Dial` refuses `https://` until N4.** Before, it dialled `https://` with the system's roots, which the plan rules out for clients. No script used it.
5. **The API client checks each redirect** with the same rule, and stops after 10. The plan did not ask for this.
6. **The server's refusal is a new code,** `A0104`, status 403. The plan named no code.
7. **The tap's interface.**
   - `--addr-file` writes the address it listens on, so the script can use port 0.
   - Each connection prints `accepted N from PEER`.
   - Connection N is recorded in `PREFIX.N.c2s` and `PREFIX.N.s2c`, mode 0600.
8. **The machine's state.** With the coordinator's approval, step 0 runs the real agent on the trial VM, as `stage4.sh` does.
   - The script refuses a machine with `/etc/nextgen/live`, and one where a nextgen server or agent runs.
   - It records the machine's network state first: IPv4 and IPv6 forwarding, the nft table `inet nextgen`, the link `nextgen0`, and the uplink's `accept_ra`.
   - On every exit path, through a trap, it kills what it started, runs `agent clean`, and unmounts the secrets ramfs.
   - It fails if the network state is not back as it was. Before and after the passing run: forwarding 0 and 0, no table, no `nextgen0`, `accept_ra` 0.
9. **`agent clean` leaves `nextgen0` and runsc's state.** The bind-mounted `/run/nextgen/runsc/null-netns` stays too.
   - The first run of step 0 passed every assertion, then failed the network comparison with `nextgen0` present.
   - I removed both on the VM as `scripts/home-trial/install.sh remove` does: `ip link del nextgen0`, `umount /run/nextgen/runsc/null-netns`, `rm -rf --one-file-system /run/nextgen/runsc`, `rmdir /run/nextgen`.
   - The script now does the same, only for what was absent before the run.
   - Inference, not checked: `stage4.sh` and `secrets-node.sh` leave `nextgen0` behind on their machine.
10. **The logs copied back** to `bin/node-link-logs` have the VM's address masked. The captures stay on the VM and are removed with the work directory.

**Found on the way, not changed.** `stage4.sh`'s `logcount` is `grep -c ... || say 0`. When the log exists and has no matching line, `grep -c` prints `0` and exits 1, so the function prints `0` twice. `waitlog`'s `[ ... -lt N ]` then fails with a syntax error, and the wait returns at once without waiting. `node-link.sh` uses a corrected copy. `stage4.sh` and `secrets-node.sh` are unchanged.

**Not verified.** The home trial machine's `NEXTGEN_LISTEN`. `install.sh`'s default is `127.0.0.1:7600`, which passes. A non-loopback value stops the server starting.

**What this means for the ADRs.**
- **ADR 0014.** Until N2, a node's session cannot cross machines:
  - the control plane serves plain HTTP only on a loopback IP;
  - the agent and the command-line tool dial plain HTTP only to a loopback IP;
  - a session upgrade without TLS from a peer that is not loopback is refused (`A0104`).

  So the first build runs on one machine until N2 and N5. Replace "In the first build a node's session runs over plain HTTP" with that. Cost: a local user who binds the plain port while the control plane is down receives what local clients send next, tokens included.
- **design.md, Nodes.** The same sentences as ADR 0014.
- **Error codes.** `A0104` is new, wherever the codes are listed.
- **ADRs 0018, 0022 and 0029.** No change from N0.

### Build log: N1

**Result.** `scripts/node-link.sh 0 1` passes on the trial VM.
- The binary was cross-built for linux/amd64 by Go 1.26.5. `GODEBUG` is unset, both in root's environment on the VM and on the laptop.
- Two Go processes on the VM complete the SecP384r1MLKEM1024 handshake: the control plane and `debug tls`.
- `go vet ./cmd/... ./internal/...` is clean.
- `debug protocol --check` still prints `ok sha256:7fa0c5f3...`.
- The same probes pass on the laptop (darwin/arm64) against a local server.
- On the laptop, over plain HTTP on loopback and with N0 and N1 in place, `scripts/stage1.sh` passes in 48 s and `scripts/stage2.sh` in 3 min 22 s.

**What the run showed.**
1. `nextgen authority` prints `sha256:` and 64 hex digits, the same pin as the server's start line. OpenSSL 3.0.13 on the VM computes the same value from `authority.pem`, so the openssl comparison was not skipped. On a directory with no store, `nextgen authority` exits 1 and makes nothing.
2. After a restart, the server prints the same pin and a probe sees it. Another directory with another root key gives another pin.
3. A backup and a restore with the same root key give the same pin:
   - the backup is made by `scripts/home-trial/backup.sh` while the server runs;
   - the restore is `nextgen restore --from B --secret-key K --dir R/server --tokens R/tokens`;
   - the restored control plane is held, prints the same pin, and a probe with that pin is welcomed.
4. The probe prints `version TLS1.3`, `group 4589`, `suite TLS_AES_128_GCM_SHA256`, `alpn http/1.1`, `leaf ecdsa-p384 ecdsa-with-SHA384`, `authority ecdsa-p384 ecdsa-with-SHA384`, the serial and the pin. The control plane logged its one request.
5. Each downgrade exits 1 on an alert from the control plane, and no request was logged.

   | Probe | The probe's error | The control plane's log |
   |---|---|---|
   | `--groups X25519` | `remote error: tls: handshake failure` | `tls: no key exchanges supported by both client and server` |
   | `--groups X25519MLKEM768,CurveP384` | `remote error: tls: handshake failure` | `tls: no key exchanges supported by both client and server` |
   | `--max-version 1.2` | `remote error: tls: protocol version not supported` | `tls: client offered only unsupported versions: [303]` |
6. Another cluster's pin exits 1. The message names both fingerprints: "the control plane's authority is not the pinned one: it is sha256:..., and the pin is sha256:...". No request was logged.
7. With `--tls-leaf-life 30s`:
   - two probes 25 s apart saw different leaf serials under the same pin;
   - a probe 32 s after the start, past the first leaf's end, was welcomed.
8. `authority.pem` is one CERTIFICATE block, mode 0644, with no PRIVATE KEY. The root key file's SHA-256 was unchanged from the first start to the end of the step.

**What was built.**
- **`internal/secrets/file.go`.** `deriveKeys` makes the DNS ownership key and the authority's seed at load and at creation. The seed is HKDF-SHA-384 of the root key, no salt, under the label "nextgen cluster authority, ECDSA P-384, 1", 48 bytes. `AuthoritySeed()` returns a copy. The seed is held in memory and never written.
- **`internal/authority/`** (new):
  - `KeyFromSeed`, `Fingerprint`, `PinOf` and `New`;
  - `Leaf`, which renews at two-thirds of the leaf's life;
  - `ServerConfig`, `ClientConfig`, `Verify` and `ParsePins`.
- **`cmd/nextgen/server_tls.go`** (new):
  - the `--listen-tls` flag;
  - the `--tls-leaf-life` test hook, refused without `NEXTGEN_TEST_HOOKS=1`;
  - the authority, the pin line and `authority.pem` at every start;
  - with `--listen-tls`, a second `http.Server` that serves HTTP/1.1 only (`Protocols`) and writes `nextgen.tls-addr` (mode 0600) before `nextgen.addr`. It removes that file at stop.
- **`cmd/nextgen/server.go`:** 10 lines at four places: the flags, the early check, the start with a deferred stop, and the stop before `Shutdown`. The `--listen` help text also says loopback only.
- **`cmd/nextgen/authority.go`** (new): the `authority` mode.
- **`cmd/nextgen/debug_tls.go`** (new): the hidden probe, wired into `debug.go`.
- **`scripts/node-link.sh`:** step 1.

**Departures from the plan.**
1. **The `authority` mode is added by `init()` in its own file,** not in `main.go`'s table, so `main.go` is unchanged; stage 3 may edit it. It shows in the usage list like any other mode.
2. **`nextgen authority` refuses a directory with no `secrets.sealed`.** `secrets.Open` would otherwise make a new root key, so the refusal ensures the command never makes one. The plan did not say this. Step 1.1 checks it.
3. **Certificate times.**
   - The authority: from an hour before the start to 10 years after it, with a random serial. The plan gave no validity.
   - The leaf: from an hour before its issue, for its life.

   `x509.Verify` checks every certificate's dates, so a client whose clock is more than an hour behind the control plane's refuses the leaf.
4. **`KeyFromSeed`'s retry.** It tries the seed itself first. If that fails, it tries HKDF-SHA-384 of the seed under "nextgen cluster authority, ECDSA P-384, 1, retry N", up to 64 times. The plan said only "the next counter". The retry path did not run: a seed fails about once in 2^190. It is not tested.
5. **The probe prints more than the plan listed.** It adds `alpn`, `authority`, and `http STATUS` after one `GET /`. With `--groups` or `--max-version`, it does not check the version and group itself, so a refusal can come only from the control plane. Step 1.5 requires the error to read `remote error: tls:`, which is an alert the probe received.
6. **The "no request logged" evidence** is a line the TLS listener prints for every request it passes on: `tls request METHOD PATH from PEER`. No headers are printed. It prints in normal running too: one line per API request or node session over TLS. The plain listener prints none.
7. **The node route is served on the TLS listener too.** The plan says the same handler. N0's refusal does not apply there, since `r.TLS` is set, and N2's binding is not built. No agent dials `https://` yet, because `nodeproto.Dial` refuses it. So nothing uses this route before N2. A verifier should know it is reachable.
8. **`--listen-tls` takes any literal IP and port,** `0.0.0.0` included. The leaf names `127.0.0.1`, `::1`, and the listen IP when it is specific.
9. **The TLS listener has no read or idle timeouts,** like the plain one. A slow client can hold a connection open. It now faces the network; the plan does not mention this.
10. **The script.** Step 1.3 makes the work directory's parent root's. `backup.sh` refuses a staging path that a user other than root could replace, and the copy step leaves the directory owned by the ssh user. The copy step now also removes a leftover copy with `sudo`.

**The plan's claims about Go, checked in the Go 1.26.5 source (`go env GOROOT`).** None is contradicted. One is incomplete:
- **Suite choice is incomplete.** "The server takes the first suite in that list that the client offered" holds for a server with AES hardware whose client prefers AES. Otherwise the server uses its no-AES order, which puts ChaCha20-Poly1305 first. Between Go peers with AES hardware the suite is AES-128-GCM, which is what the VM and the laptop showed.
- **`VerifyConnection` on the client.** In TLS 1.3 it runs in `verifyServerCertificate`, before CertificateVerify is read. CertificateVerify is then checked against the leaf's key. For a P-384 key in TLS 1.3, `signatureSchemesForPublicKey` allows only `ECDSAWithP384AndSHA384`.
- **`VerifyConnection` on the server.** It runs in `readClientCertificate` even when no client certificate is requested.
- **`x509.CreateCertificate`** already picks `ECDSAWithSHA384` for a P-384 signer. It is set explicitly anyway.
- **HTTP/2.** With `http.Server.Protocols` set to HTTP/1 only, `ServeTLS` leaves `h2` out of ALPN (`adjustNextProtos`). The probe saw `http/1.1`.
- **`GODEBUG=tlssecpmlkem=0` fails closed,** as the source (`curvePreferences`) predicts. One run on the laptop:
  - on the client, the probe fails with `tls: no supported elliptic curves for ECDHE`;
  - on the server, the probe fails with `remote error: tls: handshake failure`, and the server logs `no key exchanges supported by both client and server`.

  Neither message names the GODEBUG setting.

**Answers to the plan's "could not verify" items for N2 and N3.**
- **The protocol pin covers neither the proof's context nor the refusal codes.** `nodeproto.Pinned` and `CheckPin` hash the schema only: type names, JSON names and Go kinds. They do not cover `proofContext` ("nextgen node hello proof, protocol 2", `internal/nodeproto/key.go`) or the codes' strings.

  So N2's new context string and N3's S0111 change no hash. Version 10 has to be raised in `ProtocolMin` and `ProtocolMax` by hand, and pinned by hand as well. Inference: the hash may stay the same as version 9's, since the hello gains no field.
- **The agent never looks at a refusal's code.** In `internal/agent/agent/agent.go` (`connect`), it logs `refused CODE MESSAGE`.
  - If `StopAll` is set, it stops everything and exits.
  - Otherwise, if `RetryAfterMs` is above zero, it waits that long plus 20 ms.
  - Otherwise it backs off with jitter and retries.

  A refusal mid-session is logged, and with `StopAll` it stops everything; otherwise the session ends and the agent reconnects. `fake run` does the same. So S0111 needs no agent change: it behaves like S0101 if the server sets `RetryAfterMs`, and is retried with backoff if not.

**What this means for the ADRs.**
- **ADR 0029.** The cluster's authority's key is derived from the root key: HKDF-SHA-384 under "nextgen cluster authority, ECDSA P-384, 1", made into a P-384 key. Losing the root key loses the authority, and every node re-joins under a new pin. A restore with the same root key keeps the pin (shown by step 1.3).
- **ADR 0018.**
  - **The record cipher.** Add the exception: TLS 1.3 record protection between Go endpoints is the suite Go chooses. That is `TLS_AES_128_GCM_SHA256` between Go peers with AES hardware, seen on x86_64 and arm64. Go does not let TLS 1.3 suites be configured.
  - **The chain.** The TLS listener accepts only a P-384 chain signed with ECDSA and SHA-384. The key exchange is SecP384r1MLKEM1024 only.
  - **ML-DSA.** The derivation label names the algorithm, so an ML-DSA-87 authority is a new label and a new pin.
- **ADR 0014.** No change to the node's session yet: no agent dials TLS until N2. The restore paragraph can say a restored control plane has the same authority.
- **ADR 0022.** The API is served over TLS when `--listen-tls` is given. No client in the binary dials it until N4, except the hidden probe. A token is still a bearer token.
- **design.md.** `nextgen authority --dir DIR` prints the pin. `--listen-tls IP:PORT` serves the API and the node route over TLS 1.3, with a certificate from the cluster's authority. `authority.pem` and `nextgen.tls-addr` are output files, not state.
- **CONTEXT.md.** The plan's proposed entry, "Cluster authority", now has code behind it.

### Build log: N2

**Result.** `scripts/node-link.sh 0 1 2` passes on the trial machine (x86_64, runsc release-20261130.0), with the binary cross-built for linux/amd64 by Go 1.26.5. `go vet ./cmd/... ./internal/... ./verify/...` is clean. `go run ./cmd/nextgen debug protocol --check` prints `ok sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`, on the laptop and on the trial machine. `debug protocol --loopback` passes over plain HTTP on loopback. The binding works: the control plane reads it through `r.TLS`, and a hello proven on its own connection passes `VerifyProof` there (the control in step 2.3).

**What the run showed.**
1. The capture. The real agent dialled `https://` through a tap on loopback, with the pin, and was welcomed (1 connection). The secret-marker workload converged on the node. The agent sent 8984 bytes and received 5800. Both capture files start `16 03`. Neither holds the token, the marker (raw, or as base64 at any alignment), `PRIVATE KEY`, `nextgen-node` or `Authorization`.
2. A wrong control plane. The impostor is a second server with its own root key. The agent, given the first pin and pointed at it, logged 3 failures, each naming both fingerprints: "untrusted control plane at https://...: the control plane is not trusted: the control plane's authority is not the pinned one: it is sha256:86c1..., and the pin is sha256:a033...; retrying". The impostor logged no request and 3 refused handshakes. The SHA-256 of the agent's `key` and `incarnation` files was the same before and after.
3. A replayed hello. `debug bind` printed:
   - `attack: refused S0109 node node-a: the proof does not verify against the key, this connection's nonce and its TLS channel binding`;
   - `attack, no binding: refused S0109 ...`, the same;
   - `control: refused S0108 node node-a has a live connection, ...`. The control is a correct proof on its own connection, sent while the agent's is open. So the key, the incarnation and the hello were right in the attacks, and only the binding was wrong.

   `node node-a --field key` and `--field incarnation` were unchanged.
4. A downgrade. `debug tls --groups X25519` to the node route's listener exits 1 with `remote error: tls: handshake failure`, and no request is logged.
5. Removal over TLS. After `token remove` and `node remove`, the agent logged `refused S0110 node node-a was removed; ...` and `stopped 0 instances`, exited 3, and its key and incarnation files were gone. With a new token it was welcomed with a new key.
6. Restore, node kept. A backup by `backup.sh`, restored with `--node-kept node-a`. The restored control plane printed the same pin. The same agent directory, with the same pin and token, was welcomed. The node's key and incarnation, and the agent's two files, were unchanged.
7. Restore, node lost. The same backup, restored with `--node-lost node-a`. The agent with its old token got `401 ... error[A0100] a node session needs a node's bearer token, ...` and was not welcomed; its files were unchanged. A token added to the restored token file, with a new agent directory, was welcomed with a new key.
8. `debug protocol --check` on the trial machine prints the line above.

**What was built.**
- **`internal/nodeproto/conn.go`.**
  - `Dial(ctx, server, token, DialOptions{Pins})`. For `https://` it runs TLS over its own TCP connection with `trust.ClientConfig(pins)` (departure 7), then keeps the channel binding, `ExportKeyingMaterial("EXPORTER-Channel-Binding", nil, 32)` (RFC 9266). If the exporter fails, the dial fails. A certificate refused by `trust.Verify` comes back wrapped in `ErrUntrusted`. For `http://` (loopback only) the binding is empty.
  - `CheckServer(server, pins)`: `https://` needs a pin; `http://` still needs a literal loopback IP.
  - `Accept` reads the binding from `r.TLS` before the hijack. If `r.TLS` is set and the exporter fails, it answers 500 and opens no session.
  - `Conn.Binding()`.
  - **A failed write ends the connection.** `Send` records the error and closes the socket under TLS (`tls.Conn.NetConn().Close()`), so no close_notify is written on a corrupt state. Every later `Send` returns that error. Nothing is written on the connection again, and the session's reader then sees the end.
- **`internal/nodeproto/key.go`.** The proof's message adds the binding, length-prefixed, after the nonce, under the context "nextgen node hello proof, protocol 10". `Prove(k, nonce, binding, h)` and `VerifyProof(nonce, binding, h)`.
- **`internal/nodeproto/check.go`.** `ProtocolMin` and `ProtocolMax` are 10. Version 10 is pinned by hand to version 9's hash, with a comment that says why. A version-9 agent is refused S0106.
- **`internal/session/serve.go`.** `Serve` and `TellRemoved` verify the proof against the control plane's own binding (`nc.Binding()`), never against anything the agent sends.
- **The dialers.** The agent (`internal/agent/agent/agent.go`, `cmd/nextgen/agent.go`), `fake run` and `fake report` take `--authority PIN[,PIN]`, defaulting to `$NEXTGEN_AUTHORITY` (`cmd/nextgen/pins.go`, new). `https://` without a pin is refused at start. `debug protocol --loopback` and `verify/attack/proto.go` pass the connection's empty binding.
- **`cmd/nextgen/debug_bind.go`** (new, hidden, `NEXTGEN_TEST_HOOKS=1`), wired into `debug.go`.
- **`cmd/nextgen/server_tls.go`.** The TLS listener's timeouts (below).
- **`scripts/node-link.sh`.** Step 2. The step-1 helpers and step 0's marked workload became shared functions, so step 2 runs alone.

**The TLS listener's timeouts.** `ReadHeaderTimeout` is 10 s. net/http also uses it as the TLS handshake's deadline (the smallest positive one of the read-header, read and write timeouts), and lifts the read deadline once the headers are in. Both were checked in the Go 1.26.5 source. `IdleTimeout` is 2 minutes, set explicitly, since it defaults to `ReadTimeout`. `MaxHeaderBytes` is 64 KiB. The hijacked node route is unaffected: `Accept` clears every deadline when it takes the connection. There is no `ReadTimeout` or `WriteTimeout`, which would cut `subscribe`'s streamed responses. What stays unbounded:
- how long a response takes to write, so a client that stops reading holds its connection and its handler;
- a request body's read time (each handler limits the size, not the time);
- the number of open connections;
- everything on the plain loopback listener, which has none of these timeouts (`server.go` is not changed here).

A node's session is bounded by its own deadlines: the hello's 5 s, the silence, and each frame's write (`nodeproto.WriteTimeout`, 10 s).

**Departures from the plan.**
1. **`internal/cli/test.go` is unchanged.** It has no node-protocol dialer: `test crash`, `check outcomes` and `load` use the API. **`verify/attack/common.go` is unchanged** as well: the attacks dial plain HTTP on loopback, with an empty binding. **`cmd/nextgen/fake.go`** changes only its usage line.
2. **`debug bind` does more than the plan's three steps.** It adds a second attack, B's nonce signed with no binding, as on a plain link, which is also S0109. With `--control` it sends a correct proof on a third connection and expects S0108. It reads the key and the incarnation from the agent's directory (`--dir`).
3. **The agent logs every untrusted dial,** not each distinct error once, as it logs other dial errors. The plan's "at least 3 failures" needs it, and a wrong control plane is worth seeing each time.
4. **Step 2 retires the marked workload after the capture,** so the restores find no instance to adopt or start, and 2.5's `stopped` line reads 0 instances. Step 2 also kills step 0's agent, which step 0 leaves running, and runs `agent clean` before starting its own (`noagents`): the agent's names are the machine's.
5. **The proof's context string changed** from "protocol 2" to "protocol 10", so no proof made under the old message verifies.
6. **The S0109 message** names the binding when there is one.
7. **The authority's client side is a package of its own, `internal/authority/trust`.** The plan has `nodeproto`'s dial use `authority.ClientConfig`. That made the agent link `internal/authority`, the code that holds and issues with the authority's key, and `scripts/stage4.sh` failed its import rule: `the agent imports github.com/oldsj/k8s-nextgen/internal/authority`, then `FAIL: import rule`. `ServerName`, `Group`, `Fingerprint`, `ParsePins`, `ClientConfig`, `ErrPin` and `Verify` moved, unchanged, to `trust`, which holds no key and imports only the standard library. `internal/authority` imports it for the shared constants. `nodeproto`, `cmd/nextgen/pins.go` and `debug tls` (N1's probe, changed only for this) import only `trust`. Stage 4's import rule adds `authority/trust` and nothing else, and says why in its comment.

**Not tested.** The write-timeout rule. No step makes a write time out. It rests on reading `Send` and the Go source: `tls.Conn.Write` sets a permanent error after a timeout, and `Close` would otherwise try a close_notify. One window remains: a `Close` from another goroutine between the failed write and `abort` would try that close_notify. Inference, from the source: it fails, or the peer drops it as a bad record, and it reuses no nonce, since the sequence number advanced when the failed record was sealed.

**What this means for the ADRs.**
- **ADR 0014.**
  - A node's session beyond loopback runs over TLS 1.3 to the control plane's `--listen-tls` address. The agent dials `https://` with `--authority PIN` (or `$NEXTGEN_AUTHORITY`), and refuses to start without one. Plain HTTP stays on loopback (N0).
  - The hello's proof signs the nonce and the TLS connection's tls-exporter channel binding (RFC 9266, 32 bytes), under the context "nextgen node hello proof, protocol 10". The control plane checks it against its own end's binding. So a proof relayed from one TLS connection to another fails, even through a relay that holds a trusted certificate. On the plain loopback link the binding is empty, and the proof is bound to the nonce alone.
  - An agent whose control plane's certificate does not chain to its pin sends no hello, so nothing an impostor says, S0110 included, reaches it.
  - The restore paragraph: a restored control plane has the same pin, and a kept node's agent reconnects with it unchanged (step 2.6).
  - A failed write ends a node's connection, and nothing is written on it again.
- **ADR 0018.** The channel binding is RFC 9266's tls-exporter. TLS 1.3 makes it safe: no renegotiation, and the exporter depends on the whole handshake.
- **Node protocol.** Version 10, pinned by hand to version 9's hash: the pin covers the schema only. Versions 9 and 10 do not interoperate, since the proof's message differs. A version-9 agent gets S0106.
- **design.md, Nodes.** The same as ADR 0014. The TLS listener's timeouts, and what stays unbounded, belong with `--listen-tls`.
- **The stage 4 plan's import rule** ("Processes") changes: from `internal`, the agent imports only `nodeproto`, `timing`, `ident`, `rev` and `authority/trust`, the authority's client side, which holds no key. The agent never links `internal/authority`. The command-line tool's client (N4) should import only `trust` too.
- **ADRs 0022 and 0029.** No change from N2.

### Build log: N3

**Result.** `scripts/node-link.sh 0 1 2 3` passes on the trial machine, steps 0 to 2 as in N2's log. Build and `go vet` are clean. `go run ./cmd/nextgen debug protocol --check` prints the same line as in N2: N3 changes no frame. With N2's package split (N2's departure 7) in place, the final runs: on the laptop, over plain HTTP on loopback, `scripts/stage1.sh` passes in 49 s and `scripts/stage2.sh` in 3 min 21 s, with the changes below; on the trial machine, `STAGE4_REQUIRE=1 scripts/stage4.sh` passes, its import checks included, and so does `scripts/node-link.sh 0 1 2 3` again. `stage4.sh` leaves `nextgen0`, `/run/nextgen` and its copy in `/var/tmp/nextgen-stage4` on the host, as it did before this track: node-link's run after it found `nextgen0` present and left it so. They were removed by hand after the runs, and the host then showed forwarding 0 and 0, no nft table, no `nextgen0` and no `/run/nextgen`, as before the first run.

**What the run showed (step 3, over TLS, fake nodes at time scale 10: the session expires 3 s after the node is last heard).**
1. A stolen token without the key. Fake `nl-a` joined with T1 and was stopped (SIGSTOP). A second fake with T1 and a fresh key got 1 S0101, waited the time it named, until the session expired, then got S0111 10 times in 9 s (three times the expiry) and was never welcomed. After its first S0111 it was refused nothing else. `node nl-a --field key` kept the first key's fingerprint, checked every 0.5 s. The refusal reads: `refused S0111 node nl-a's recorded key sha256:2b44... was last seen live at ...01.311Z, and this agent brings another key, sha256:be7a..., with a token added ...01.265Z. A new key needs a token for the node added after the recorded key was last seen: on the control plane's machine, nextgen token add --file TOKENS --node nl-a, and give the agent that token`.
2. A legitimate replacement. T2 was added. The second fake, restarted on the same directory with T2, was welcomed, and the key field changed to its key. The first fake, resumed, got S0102 and exited 3.
3. After a restart. T3 was added, then the control plane restarted. A third fake with T3 and a fresh key got 1 S0101 while the restarted control plane waited for the recorded node, then S0111, and the key did not change. With T4, added after the restart, it was welcomed with its new key.
4. `STEPS=5 NEXTGEN=<the binary> scripts/stage2.sh` on the trial machine passes: C2, with a token added after C1 was stopped, is refused S0101, then welcomed; after the restart C1 gets S0102 and exits 3.

**What was built.**
- **`internal/authz/authz.go`.** `Tokens.Added(hash)` returns the token line's time, or "" if it has none. `AddedAfter(added, at)` is true only if the time parses and is after `at`. It is the restore lock-out's `notAfter`, so it compares the same way and fails closed the same way.
- **`internal/api/nodes.go`.** The node route passes the token's hash, its time and the token file's path to `Registry.Serve`, as a `session.Token`.
- **`internal/session/serve.go`, `open()`.** In the takeover branch, after S0101 has passed (the live session expired) and only when the hello's key differs from the recorded one: the token's time must be after the node's last-seen time, or the hello is refused S0111, with no retry time. The message names both keys, both times and `nextgen token add --file F --node NAME`. A hello with the recorded key, a first join and a join after `node remove` are unchanged.
- **Last seen (`internal/session/session.go`, the `node` struct's `seen`).** Wall clock, as token times are, held in memory per node and never stored. It is set at each welcome, whose key is then the recorded one, and whenever the session's own liveness clock (`heard`) moves: each frame read on the current connection, and that connection's end from the agent's side. A silent connection's end, by the control plane's read deadline, does not set it. Before any of these, the control plane's start stands for it. While the current connection is still open, the check uses "now".
- **`scripts/node-link.sh`.** Step 3. The laptop now also copies `scripts/stage2.sh` and `examples/stage2` to the host, for 3.4.
- **`scripts/stage2.sh`.** Each place an agent with a new key replaces one under a recorded name gets a token added at the point the replacement becomes legitimate, and uses it. Step 5 (the plan's change): after C1 is stopped, before C2 starts. Step 6: D2 waits, refused S0101, while D1 lives; once D1 is killed, a token is added and D2 restarts with it on the same directory, so with the same key and incarnation, and still takes over between one and one and a half expiries after D1 died (3.1 s on the laptop). Steps 11, 15 and 17: before each new `fake-f` directory (f11, f15, f17; step 9's agent was the last under that name). Step 18: before `fake-i`'s f18 (step 16's was f16) and before `fake-h`'s f18h (step 12's was f12h). The release-overlay part of step 8 is untouched.

**Decision 8 costs more than the plan said.** The plan lists the restart and the reinstalled machine. In practice every replacement of an agent under a recorded node name with a new key needs a token added after the old agent was last seen: a reinstall, a new or wiped state directory, a second agent taking over a dead one. Six of stage 2's nineteen steps relied on the old behaviour, with seven agent starts: steps 5, 6, 11, 15, 17 and 18. Each now adds a token at the point the replacement becomes legitimate. Other costs:
- The token must be added after the old agent's last frame. Added while the old agent still runs, it is refused once that agent is heard again. So the order is: stop or lose the old agent, then `token add`, then start the new one.
- After a restart of the control plane, a token added before the restart is refused for a new key (3.3), since last seen is in memory and the start stands for it.
- The control plane ending a connection itself, on a failed write, counts as a sighting, as it counts as hearing the node today. That makes last seen later, never earlier: it fails closed and can cost one more `token add`.
- Only the refusal and the log say why. There is no stored record of when a key was last seen.
- A stolen token for a node that has never joined can still join it first. A token file written on a machine with another clock is not covered.

**Departures from the plan.**
1. **No change to `internal/agent/agent/agent.go` or `cmd/nextgen/fake_run.go`.** What an unknown code does today was confirmed first: both act on a refusal's `StopAll` and `RetryAfterMs` only, never its code. S0111 carries neither, so both retry with a jittered backoff capped at the reconnect cap (3 s at time scale 10). 3.1 shows it: 10 tries in 9 s, each S0111.
2. **"Last seen" is the last time the key was heard, not the time its session ends.** Decision 8 sets it "when that key's session ends". Read as the session's expiry, that would refuse the plan's own change to stage 2 step 5: C1 is stopped, the token is added, and C1's session ends 3 s later, after the token. The key was last seen live at its last frame, so last seen follows the session's liveness clock, on the wall clock.
3. **Stage 2 steps other than 5 changed,** with the supervisor's agreement: steps 6, 11, 15, 17 and 18, as listed under What was built. Step 6's D2 restarts once with the new token; its S0101 checks, its takeover window and its one `node_session` decision are as before. No assertion was removed or loosened.
4. **3.4 runs on the trial machine,** not the trial VM, which stage 3 is using.
5. **`Registry.Serve` takes a `session.Token`** (hash, time, file path) in place of the bare hash.

**What this means for the ADRs.**
- **ADR 0014.**
  - A new key for a recorded node needs a token for that node added after the recorded key was last seen live; otherwise S0111. The designed replacement path stays ("takes over only after that session expires"), and now also needs that token.
  - Last seen is the wall-clock time the control plane last heard the recorded key's agent, held in memory per node, with the control plane's start as its floor. Its costs are the list above, the stage 2 count included.
  - It composes with the restore lock-out: a lost node already needs a token added after the restore, which is after the restart.
  - Overturning to a stored field (decision 8 C) would keep last seen across a restart; it is a store change, after stage 3's first slice.
- **The refusal codes.** S0111 is new: no retry time, no stop. The agent and `fake run` retry it like any other.
- **design.md, Nodes.** The replacement sentence gains the token rule, and the operator's order: stop the old agent, add a token, start the new one.
- **The home trial.** A reinstalled node, or a node whose state directory is wiped, needs `nextgen token add --node NAME` again. Stage 4's removal path (`node remove`, then a new token) is a first join and is unchanged.
- **ADR 0018, ADRs 0022 and 0029.** No change from N3.

### Build log: verification fixes

**Result.** The verification's M1 and L1 to L3 are fixed. L4, the macOS directory left after a failed bind, is not this track's and is unchanged. M1's reproduction is now step 2.9 of `scripts/node-link.sh`, and it is an assertion: the run fails unless the agent refuses the impostor.

**M1 before and after (step 2.9, on the trial machine, the impostor running as `nobody` with `setpriv`).**
- **Before, the control.** The plain link, with the agent under the test hook: the control plane is stopped, and the verifier's `nodelink impostor` takes its port. The agent logs `refused S0110 node removed (sent by an impostor on loopback)`, exits 3 and loses its key and incarnation, and the impostor logs a bearer token of 43 characters. This is the verifier's result, run again.
- **The refusal.** Without `NEXTGEN_TEST_HOOKS=1`, `nextgen agent --server http://127.0.0.1:P` exits 1 before it makes its directory: "the agent dials only https:// with --authority, on loopback too", naming `--listen-tls`, `nextgen authority` and the hook.
- **After.** The agent dials `https://127.0.0.1:P --authority PIN`, without the hook, and is welcomed. The control plane is stopped and the impostor takes the TLS port. The agent logs `cannot reach the control plane at https://127.0.0.1:P: tls: first record does not look like a TLS handshake; retrying`. After 10 s the agent still runs, was refused nothing, its key and incarnation hash the same, and the impostor's log has no request and no token. The control plane restarts on the same port, and the agent is welcomed again.

**What was built.**
- **`cmd/nextgen/agent.go`.** The real agent refuses to start unless `--server` is `https://`, on loopback too, unless `NEXTGEN_TEST_HOOKS=1`. `nodeproto.CheckServer` still requires the pin for https and a loopback IP for http. `fake run` is unchanged: fake nodes and the stage scripts keep plain loopback.
- **The home trial.** `scripts/home-trial/install.sh` starts the server with `--listen-tls 127.0.0.1:7643` as well as the plain `--listen 127.0.0.1:7600`. After the server starts, it reads the pin with `nextgen authority --dir /var/lib/nextgen/server --secret-key KEY` and writes `NEXTGEN_SERVER=https://127.0.0.1:7643` and `NEXTGEN_AUTHORITY=PIN` into `agent.env`, replacing any earlier lines, then starts the agent. `nextgen-server.service` passes `--listen-tls ${NEXTGEN_LISTEN_TLS}`. `nextgen-agent.service` changes only its comment, since the agent reads `NEXTGEN_AUTHORITY` from its environment. The owner's commands on the machine keep the plain loopback port. Nothing else about the home trial changes.
- **Scripts moved to TLS with the pin.** Each starts its server with `--listen-tls 127.0.0.1:0`, reads the pin with `nextgen authority`, and gives the agent `https://` and `--authority`: `scripts/stage4.sh`, `scripts/secrets-node.sh`, `scripts/home3-postgres.sh` and `verify/attack/level2-image-symlink.sh`. `stage4.sh` keeps `NEXTGEN_TEST_HOOKS=1` on its agents, as before, for `--die-after-ready` and `--machine-id`; on a restart it keeps both ports, so the agent's URL and pin stay the same.
- **L1, `internal/authority/trust/trust.go`.** `Verify` requires the leaf to name `ExtKeyUsageServerAuth` itself. A leaf with no extended key usage, which Go reads as any usage, is refused: "the control plane's certificate does not name server authentication among its extended key usages". The authority's leaves already name it.
- **L2, `cmd/nextgen/server_tls.go`.** The TLS listener's handler sets a 30 s read deadline on a request that carries a body (`Content-Length` not 0), and lifts it when the body has been read to its end, so a handler that streams its answer, and the node route after it takes over the connection, are not cut. The node route's upgrade has no body. With the verifier's `nodelink hold -mode slowbody`, the connection is now closed after 30.0 s with `HTTP/1.1 401 Unauthorized`; before, it stayed open past 45 s.
- **L3, `internal/api/client.go` and `internal/cli/test.go`.** `api.Dial` builds the client's own transport, never `http.DefaultTransport`, so no proxy from the environment, and its redirect check holds each redirect to the rule the first URL meets. `nextgen load` no longer replaces the client's `http.Client`; it raises the idle connections with `Client.Conns(n)`. With the verifier's redirector answering 307 to the machine's own address, `load` now stops at the redirect ("plain http:// is dialled only to a loopback IP"), and a tap on that address counts 0 connections.

**The TLS listener's timeouts (L2), all of them.**
- **The handshake, the request line and the headers:** 10 s (`ReadHeaderTimeout`, which also bounds the handshake). A silent client, or one that sends its headers slowly, is closed at 10 s.
- **A request's body:** 30 s from the handler's start, whatever the token, lifted once the body is read.
- **Between requests on one connection:** 2 minutes (`IdleTimeout`).
- **Headers' size:** 64 KiB (`MaxHeaderBytes`).
- **No `ReadTimeout` and no `WriteTimeout`.** Either would cut a subscription's stream and the node's session, which outlive any fixed time. The node route sets its own deadlines once it takes the connection over.

**What a client with no token can still hold open.**
- **Any number of connections.** Nothing bounds the count. Each is closed 10 s after it opens unless it sends a request, and 2 minutes after its last answer unless it sends another. Each request without a token is answered 401 at once. So a client that sends a cheap request at least every 2 minutes keeps each connection, one file descriptor and one goroutine each, for as long as it likes, until the process runs out of file descriptors. The verifier's cost for measuring that is about 15 minutes on the trial machine; it was not run.
- **Nothing beyond that.** A response to a request without a token is a few hundred bytes, so a slow reader holds no handler. With a token, a slow reader of a long answer, such as a subscription, holds its handler: there is no write deadline.
- **The plain loopback listener** has the same handler and server settings apart from TLS; it is reachable only from the machine.

**Departures from the plan and the brief.**
1. **Step 0.4's baseline runs the real agent over plain loopback with `NEXTGEN_TEST_HOOKS=1`.** The baseline measures what the plain link carries, so it must be plain. Every other real agent in the scripts dials TLS with the pin.
2. **M1's reproduction is step 2.9,** in the step that builds the node's session over TLS, not a step of its own. The laptop now also builds `verify/attack/nodelink` and copies it to the host for it; the impostor runs as `nobody` through `setpriv`, which the trial machine has.
3. **`secrets-node.sh`, `home3-postgres.sh` and `level2-image-symlink.sh` were moved but not run.** They target the laptop's test VM or the build machine, which this track does not use. Each change is the one `stage4.sh` and the home trial show working.
4. **The verifier's `trust_test.go` changed one case.** The leaf with no extended key usage was expected to pass, as L1's evidence; it now expects the refusal. `go test ./verify/attack/nodelink/` passes.
5. **`Client.Conns`** is new, so that `load` keeps `Dial`'s transport and redirect rule.
6. **The home trial's TLS port is fixed, 7643,** beside the plain 7600, so `agent.env` can name it before the server has started once. The pin is read after the server's first start and does not change while the root key stays.
7. **The cumulative patch after part 1 already held part of part 2.** The parts were built in one tree; part 2's patch is the reference for L1 to L3.

**What this means for the ADRs.**
- **ADR 0014 and design.md's limit "A false removal over plain HTTP".** The real agent no longer dials plain HTTP, on loopback either, outside the test hook; the home trial's agent dials TLS on loopback with the pin. The recorded cost, "acceptable while both run on one machine", now applies only to fake nodes and to agents run under the test hook. The plan's sentence "only the real control plane can send S0110" holds for the real agent. The ADR 0014 text the plan proposes ("On the plain loopback link, root on the machine can") should read: "The agent dials only TLS with the pin, on loopback too; plain HTTP on loopback serves the owner's commands and the test scripts' fake nodes." The cost to add to the plain loopback listener: a local user who binds its port while the control plane is down receives what local clients send next, the owner's token included.
- **ADR 0018.** The leaf must name server authentication; an absent extended key usage is refused.
- **ADR 0022.** The API's listeners bound a request's body to 30 s and leave the connection count unbounded, as listed above.
- **The home trial.** An existing installation gets the TLS listener and the pin when `install.sh` runs again; its tokens and store are kept.

### Build log: N4

**Result.** `scripts/node-link.sh 4` passes on the trial machine, and so does the whole script, twice in a row (see N5's log). `go vet` and the build are clean. The protocol is unchanged at version 10: `debug protocol --check` prints `ok sha256:7fa0c5f3...` (the full line under N5).

**What step 4 showed.**
1. **The tool over TLS.** `status`, `apply`, `view` and `history` with `--server https://127.0.0.1:P --authority PIN --token T` work; the tenant's history reads `rev 1.1 at index 1.6 by owner, live`. `NEXTGEN_AUTHORITY` in place of `--authority` works. The TLS listener logged each request.
2. **Through a tap,** `secret set` of a fresh marker: 1 connection, about 2.4 KB to the control plane and 4.7 KB back, both starting `16 03`. The capture holds neither the owner's token nor the marker, raw or as base64 at any alignment, and no `PRIVATE KEY`, `Authorization`, `POST` or `HTTP/1.1`.
3. **A wrong control plane** (another cluster's TLS listener, given this cluster's pin): `status` exits 1 with `the control plane is not trusted: the control plane's authority is not the pinned one: it is sha256:<theirs>, and the pin is sha256:<ours>`. The impostor logged no request, so the token was not sent.
4. **`https://` with no pin** exits 1 before any connection ("https:// needs the cluster's authority pin, --authority sha256:HEX (or $NEXTGEN_AUTHORITY)"); a tap in front of the control plane counted 0 connections.
5. **`--server http://<the machine's own address>:P`** exits 1 before any connection ("plain http:// is dialled only to a loopback IP ..."); a tap on that address counted 0.

**What was built.**
- **`internal/api/client.go`.** `Dial(dir, server, token, pins)`. `https://` needs at least one pin, and the transport's TLS settings are `trust.ClientConfig(pins)`: TLS 1.3, the hybrid group only, the chain checked against the pinned authority and never the system's roots. The transport speaks HTTP/1.1 only (`Protocols` with only HTTP/1), takes no proxy from the environment, dials in 30 s and handshakes in 10 s. Plain `http://` still dials only a literal loopback IP; any other scheme is refused. Each redirect is held to the same rules. A refused certificate is reported as `ErrUntrusted`, not as a lost connection, so the command exits 1, not 4.
- **`internal/cli/cli.go`.** The connection flags gain `--authority`, defaulting to `$NEXTGEN_AUTHORITY`, parsed with `trust.ParsePins`, and passed to `api.Dial`. Nothing else in the file changed; it sits on top of stage 3 slice 2's change to the same file.
- **`scripts/node-link.sh`.** Step 4.

**Departures from the plan.**
1. **`status` and `history` in place of `id`.** `id` prints a new identity and never dials (as step 0's note says). `status` answers over TLS, and `history --id` of the tenant the step made names the owner as its writer.
2. **A refused control plane exits 1, not 4.** Exit 4 means a lost connection, which a retry may cure; a refused certificate is not cured by a retry.
3. **The plan names `authority.ClientConfig`.** It is `trust.ClientConfig`, after N2's package split.

**Not refused, and said so.**
- A stolen person's token works over TLS from anywhere that reaches the API, until it is removed. TLS does not bind it to a key.
- A token sent on the plain loopback listener can be replayed over TLS.
- A pin copied from an untrusted channel trusts the wrong control plane.
- Any leaf the cluster's authority signs for the fixed name is accepted; the pin names the authority, not the control plane's current certificate.
- `--dir` still reads `nextgen.addr` and dials the plain loopback listener: a tool on the control plane's machine uses plain HTTP unless it is given `--server https://... --authority`.
- A client with no token can hold TLS connections open, as listed under "Build log: verification fixes".

**What this means for the ADRs.**
- **ADR 0022.** As the plan proposes: beyond loopback the API is TLS only, and a token is still a bearer token. Add: the tool takes the pin as `--authority` or `NEXTGEN_AUTHORITY`, the same as the agent.
- **design.md.** The tool's channel to the control plane is built over TLS with the pin, as the node's is.

### Build log: N5

**Result.** `scripts/node-link.sh` passes on the trial machine twice in a row, with every step (0 to 5 and M1's step 2.9): 2 min 33 s and 2 min 48 s. After that:
- on the laptop, over plain HTTP on loopback, `scripts/stage1.sh` passes in 50 s and `scripts/stage2.sh` in 3 min 22 s;
- on the trial machine, `STAGE4_REQUIRE=1 scripts/stage4.sh` passes in 1 min 50 s, its agents now over TLS with the pin;
- `scripts/home1.sh` passes in 44 s with the TLS install.

`go run ./cmd/nextgen debug protocol --check` prints `ok sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`: protocol version 10, and no frame changed.

**What step 5 showed.**
1. **The network.** The namespace `nl-peer` and a veth pair, `nlh0` on this machine and `nlp0` in the namespace, on the first of four candidate /30 ranges that no address or route on the machine uses (10.250.47.0/30 on the trial machine). The control plane listens for TLS on the veth address, `--listen-tls 10.250.47.1:0`; its plain listener stays on 127.0.0.1.
2. **Two nodes, both over TLS.** The fake node `nl-2` runs in the namespace and dials, through a tap also in the namespace, the veth address with the pin. The real agent `nl-1` runs on the machine and dials `https://10.250.47.1:P` with the pin, without the test hook. Both are welcomed, and `list node_session --tenant root` lists `nl-1` and `nl-2`, both live; `node NAME --field session` shows each one's open session.
3. **The marker workload on nl-2.** `marked`, which mounts a secret holding a fresh marker, converges on `nl-2`, which logs `secret marked/0 generation 1: marker version 1 (value 49 bytes) as file /run/secrets/marker mode 0400`: the value crossed. The tap's capture, about 8 KB from `nl-2` and 5.6 KB to it, starts `16 03` in each direction and holds no token, no marker (raw or base64), no `PRIVATE KEY`, no `nextgen-node` and no `Authorization`.
4. **Plain HTTP from the namespace.** A connection to the veth address on the plain listener's port is refused ("Connection refused"). A plain request to the TLS port is answered `HTTP/1.0 400 Bad Request`, "Client sent an HTTP request to an HTTPS server", and reaches no handler. `fake run --server http://10.250.47.1:P` exits 1 before it makes its directory: "plain http:// is dialled only to a loopback IP".
5. **Removal over TLS.** `node remove nl-2` ends `nl-2`'s session (`connection lost: EOF`). It dials again through the tap, and its hello is refused `S0110 node nl-2 was removed; stop every instance, delete the key and the incarnation, and exit`. It exits 3, its key and incarnation are gone, and `nl-1` keeps its session. Every capture file starts `16 03`, and none holds `S0110` or the token in the clear.
6. **Nothing left.** After the step: no namespace `nl-peer`, no link `nlh0`, no address in the range, no process of the run. The network state compared at the script's end (forwarding, the nft table, `nextgen0`, `accept_ra`, the namespace and `nlh0`) is as it was before.

**What was built.**
- **`scripts/node-link.sh`.** Step 5. The namespace and the veth pair are deleted on every exit path: by the step itself, by the cleanup trap when the run made them (a marker file in the run's directory says so), and by the laptop's last-resort cleanup on the same marker. The laptop also checks that neither is left. No Go code changed for N5.

**Departures from the plan.**
1. **`nextgen node` lists no nodes;** it shows one by name. `list node_session --tenant root` lists the joined nodes, and `node NAME --field session` shows each open session.
2. **S0110 arrives on a second connection.** The removal ends the session first; the node's next hello is refused S0110. Both connections cross the tap over TLS.
3. **"connection refused" is for the plain listener's port.** The plain listener is on loopback only, so its port on the veth address refuses the connection. The TLS port answers a plain request with Go's 400 and nothing reaches the API.
4. **The marker workload is retired before `nl-2` is removed,** so it is not placed again on `nl-1`, which would pull and run it under runsc. `nl-2` logs `stopped 0 instances`.
5. **The tap runs in the namespace,** in front of `nl-2`: `nl-2` dials the tap on the namespace's loopback, and the tap carries the connection across the veth pair. The real agent dials the veth address directly.
6. **The range is chosen by the script** from four candidates, each refused if any address or route on the machine falls in it.

**What replaces the refusals.** As the plan says: plain HTTP stays on loopback only, for the owner's commands and fake nodes; the real agent and every node beyond loopback need TLS with the pinned authority, a binding-bound proof and a key-bound token.

**What this means for the ADRs.**
- **ADR 0014.** The changes the plan lists stand, with the M1 change under "Build log: verification fixes": a second node joins over TLS with the pin, and removal reaches it over TLS, shown on a second network namespace. A namespace on one machine shares the kernel and the clock; it shows the network path, not a second machine's failures.
- **design.md, Build path.** The first build's limit "a second node" is lifted for the link: a node beyond loopback joins, is placed work and is removed over TLS.
- **ADR 0018, 0022, 0024 and 0029.** No change from N5.

**After the runs, on the trial machine.**
- `stage4.sh` left `nextgen0`, `/run/nextgen` (runsc's null-netns mount) and `/var/tmp/nextgen-stage4`, as it did before this track. They were removed by hand.
- After `home1.sh` the machine showed none of these: `/etc/nextgen`, `/run/nextgen`, `/usr/local/bin/nextgen`, a nextgen unit, an nft table, `nextgen0`, a network namespace, a veth link, or a nextgen listener or process. Forwarding was 0 and 0.
- The directories under `/var/tmp` that were there before the track are still there.
