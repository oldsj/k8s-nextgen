package nodeproto

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority/trust"
)

const (
	Format     byte = 1 // JSON
	Capability      = 1
	// CapabilitySignIn is the capability an agent sends in its Hello once it enforces a
	// route's who: it serves a signed-in route only through sign-in, and never as public
	// (plans/c4-sign-in.md, "Build log: C4 (control plane)"). The control plane sends a
	// signed-in route, and any SignIn entry, only to a node whose Hello carries at least this.
	// An agent that sends Capability is sent its gateways without those routes.
	CapabilitySignIn = 2
	MaxFrame         = 4 << 20

	// Upgrade is the protocol name in the HTTP Upgrade header, and Path the route.
	Upgrade = "nextgen-node/1"
	Path    = "/v1/node/connect"

	// WriteTimeout bounds one Send, so a peer that stops reading cannot hold a writer for ever.
	WriteTimeout = 10 * time.Second

	// OutputSince is the first protocol version that carries an execution's output
	// (OutputRequest and Output). OutputMax is the most one request may ask for, and OutputPart
	// the most one Output part carries: an answer of OutputMax is 16 parts, each a frame far
	// below MaxFrame, so a read never holds the session's writer for long. CursorMax is the
	// longest cursor (Output.Next) a node may give: a longer one ends that request.
	OutputSince = 11
	OutputMax   = 1 << 20
	OutputPart  = 64 << 10
	CursorMax   = 256

	// FilesSince is the first protocol version that carries an instance's declared files
	// (Assignment.files, Execution.file_path and file_error; plans/home-cluster.md, 1.2).
	FilesSince = 12

	// GroupsSince is the first protocol version that carries a signed-in route's groups
	// (Route.groups; plans/home-cluster.md, 1.3). A route that has groups is sent to no session
	// below it.
	GroupsSince = 13

	// BuiltInSince, TenantSince and BackupSince are the first protocol version that carries
	// release 10's shapes (plans/release-10-shapes.md): a gateway's built-in sign-in
	// (SignIn.built_in) and a members route (Route.members); an instance's tenant path
	// (Assignment.tenant); and a volume's backup and restore orders and the node's runs
	// (Volume.backup, Volume.restore, Report.backups). Two tenants' slice N2 fills the tenant
	// path, and the sign-in, members and backup slices fill theirs, each only for a session at 14 and above. The slice
	// that fills one withholds it from a session below its version, as GroupsSince does.
	BuiltInSince = 14
	TenantSince  = 14
	BackupSince  = 14

	// FileDigestSince is the first protocol version that carries a declared file by its digest
	// (File.digest) and the node's fetch of what it lacks (FileRequest, FileContent; plans/
	// release-11.md, decisions 9 and 10). Release 11's slice F2 sends a session at 15 and above
	// each file by digest, and a session below 15 the bytes inline, as release 10 did. Until F2,
	// every session is sent the bytes inline. RestoreOrder.key_id is version 15's too, left out
	// for a session below it (schema.go).
	FileDigestSince = 15

	// PathSince is the first protocol version that carries the path between nodes
	// (plans/release-12.md, "Node protocol 16"): the node's mesh key and endpoint in the Hello,
	// its peers, an instance's callers on other nodes and a backend's readiness there. A session
	// below it is sent none of them, and no node is sent it as a peer: its calls and backends
	// across fail closed. Release 12's slice C fills them.
	PathSince = 16

	// SetSince is the first protocol version that carries a backup set (plans/release-13.md,
	// "Node protocol 17"): BackupOrder.set and BackupRun.set. A session below it is sent each
	// order alone, with no set, as release 12 sends it (decision 8). Release 13's slice T1 fills
	// them.
	SetSince = 17

	// BindingLabel and BindingSize are RFC 9266's tls-exporter channel binding: the TLS
	// connection's exporter value under this label, with an empty context, 32 bytes. The
	// hello's proof signs it (protocol 10), so a proof made on one TLS connection fails on any
	// other. A plain loopback link has none: its proof is bound to the nonce alone.
	BindingLabel = "EXPORTER-Channel-Binding"
	BindingSize  = 32
)

// Conn is one node connection after the upgrade. It is the only path to the protocol's bytes.
// Recv is for one reader; Send may be called from several goroutines.
type Conn struct {
	nc      net.Conn
	br      *bufio.Reader
	wmu     sync.Mutex
	werr    error // the first Send that failed; guarded by wmu
	nonce   []byte
	binding []byte
	// Tap, when set, is given each received frame's JSON payload as it came, before it is
	// decoded; it must not keep or change the slice. Only the fake node's hidden test hook sets
	// it, to show that a session below a version is sent byte for byte what the release before
	// sent it (plans/release-12.md, slice S0). It runs on Recv's goroutine.
	Tap func(payload []byte)
}

// Nonce is the connection's nonce from the upgrade, which the hello's proof signs.
func (c *Conn) Nonce() []byte { return c.nonce }

// Binding is the connection's TLS channel binding (BindingLabel) as this end computed it,
// which the hello's proof signs; nil on a plain link.
func (c *Conn) Binding() []byte { return c.binding }

// Send writes one frame: the format byte, a 4-byte big-endian length, then the JSON payload.
func (c *Conn) Send(m Msg) error {
	if n := m.count(); n != 1 {
		return fmt.Errorf("a frame carries exactly one message, this one %d", n)
	}
	p, err := json.Marshal(m)
	if err != nil {
		return err
	}
	if len(p) > MaxFrame {
		return fmt.Errorf("a frame of %d bytes is over the %d-byte limit", len(p), MaxFrame)
	}
	b := make([]byte, 5+len(p))
	b[0] = Format
	binary.BigEndian.PutUint32(b[1:5], uint32(len(p)))
	copy(b[5:], p)
	c.wmu.Lock()
	defer c.wmu.Unlock()
	if c.werr != nil {
		return c.werr
	}
	c.nc.SetWriteDeadline(time.Now().Add(WriteTimeout))
	if _, err = c.nc.Write(b); err != nil {
		// A failed write ends the connection, and nothing is written on it again: after a write
		// has timed out, a TLS connection's state is corrupt (crypto/tls, Conn.SetDeadline). The
		// socket is closed under TLS without a close_notify, which would be one more write. The
		// reader then sees the end, and the session ends with it.
		c.werr = fmt.Errorf("the connection ended on a failed write: %w", err)
		abort(c.nc)
	}
	return err
}

// abort closes a connection without writing to it: under TLS the socket is closed, so no
// close_notify alert is sent on a connection whose state may be corrupt.
func abort(nc net.Conn) {
	if tc, ok := nc.(*tls.Conn); ok {
		tc.NetConn().Close()
		return
	}
	nc.Close()
}

// Recv reads one frame, checks its format, its size and the union, and decodes it. Any error
// leaves the connection unusable; the caller closes it.
func (c *Conn) Recv() (Msg, error) {
	var h [5]byte
	if _, err := io.ReadFull(c.br, h[:]); err != nil {
		return Msg{}, err
	}
	if h[0] != Format {
		return Msg{}, fmt.Errorf("frame format %d, want %d (JSON)", h[0], Format)
	}
	n := binary.BigEndian.Uint32(h[1:])
	if n > MaxFrame {
		return Msg{}, fmt.Errorf("a frame of %d bytes is over the %d-byte limit", n, MaxFrame)
	}
	p := make([]byte, n)
	if _, err := io.ReadFull(c.br, p); err != nil {
		return Msg{}, err
	}
	if c.Tap != nil {
		c.Tap(p)
	}
	var m Msg
	if err := json.Unmarshal(p, &m); err != nil {
		return Msg{}, fmt.Errorf("a frame does not decode: %v", err)
	}
	if k := m.count(); k != 1 {
		return Msg{}, fmt.Errorf("a frame carries %d messages, want exactly 1", k)
	}
	return m, nil
}

func (c *Conn) SetReadDeadline(t time.Time) error { return c.nc.SetReadDeadline(t) }
func (c *Conn) Close() error                      { return c.nc.Close() }

// RemoteAddr is the peer's address, for logs.
func (c *Conn) RemoteAddr() string { return c.nc.RemoteAddr().String() }

func (m Msg) count() int {
	n := 0
	for _, set := range []bool{m.Hello != nil, m.Welcome != nil, m.Refused != nil, m.Assign != nil,
		m.Report != nil, m.Ack != nil, m.Ping != nil, m.OutputRequest != nil, m.Output != nil,
		m.FileRequest != nil, m.FileContent != nil} {
		if set {
			n++
		}
	}
	return n
}

// Kind names the message a frame carries: "hello", "welcome" and so on, as on the wire.
func (m Msg) Kind() string {
	switch {
	case m.Hello != nil:
		return "hello"
	case m.Welcome != nil:
		return "welcome"
	case m.Refused != nil:
		return "refused"
	case m.Assign != nil:
		return "assign"
	case m.Report != nil:
		return "report"
	case m.Ack != nil:
		return "ack"
	case m.Ping != nil:
		return "ping"
	case m.OutputRequest != nil:
		return "output_request"
	case m.Output != nil:
		return "output"
	case m.FileRequest != nil:
		return "file_request"
	case m.FileContent != nil:
		return "file_content"
	}
	return ""
}

// LoopbackIP says whether host is a literal loopback IP: 127.0.0.0/8 or ::1, an IPv4-mapped
// form included. A name, localhost included, is not: what a name resolves to can change.
func LoopbackIP(host string) bool {
	a, err := netip.ParseAddr(host)
	return err == nil && a.Unmap().IsLoopback()
}

// CheckServer refuses a control plane URL this build will not dial, before any connection:
//   - https:// without a pin (`--authority`): nothing would say which control plane to trust;
//   - plain http:// to anything but a literal loopback IP, since what crosses a plain link (the
//     node's token, secret values, certificate keys) would cross a network in the clear;
//   - any other scheme.
func CheckServer(server string, pins []string) error {
	u, err := url.Parse(server)
	if err != nil {
		return err
	}
	switch u.Scheme {
	case "https":
		if len(pins) == 0 {
			return fmt.Errorf("%s: https:// needs the cluster's authority pin, --authority sha256:HEX (or $NEXTGEN_AUTHORITY), as `nextgen authority --dir DIR` prints it on the control plane's machine", server)
		}
		if u.Hostname() == "" {
			return fmt.Errorf("%s: no host", server)
		}
		return nil
	case "http":
		if !LoopbackIP(u.Hostname()) {
			return fmt.Errorf("%s: plain http:// is dialled only to a loopback IP (127.0.0.1 or [::1], written as an IP): beyond this machine the node's token and secret values would cross in the clear; use https:// with --authority", server)
		}
		return nil
	}
	return fmt.Errorf("%s: a node's session is dialled with https://, or with http:// to a loopback IP", server)
}

// DialOptions are what Dial needs beyond the URL and the token.
type DialOptions struct {
	// Pins are the cluster's authority pins (trust.ParsePins). https:// needs at least one,
	// and the control plane's certificate must chain to one of them (trust.Verify).
	Pins []string
}

// ErrUntrusted is wrapped by Dial's error when the control plane's certificate is refused: it
// does not chain to a pinned authority, or breaks another of trust.Verify's rules.
var ErrUntrusted = errors.New("the control plane is not trusted")

// Dial is the agent's side. It dials TCP itself, runs TLS over it for https://, and writes the
// upgrade request by hand, so the returned Conn keeps read deadlines on its own net.Conn.
// server is the control plane's base URL, such as "https://192.0.2.10:7643" or
// "http://127.0.0.1:7070", refused by CheckServer before any connection. Over TLS the control
// plane must verify against o.Pins (trust.ClientConfig), and the Conn keeps the
// connection's channel binding for the hello's proof. ctx bounds the dial, the handshake and
// the upgrade only.
func Dial(ctx context.Context, server, token string, o DialOptions) (*Conn, error) {
	if err := CheckServer(server, o.Pins); err != nil {
		return nil, err
	}
	u, err := url.Parse(server)
	if err != nil {
		return nil, err
	}
	host := u.Host
	if u.Port() == "" {
		port := "80"
		if u.Scheme == "https" {
			port = "443"
		}
		host = net.JoinHostPort(u.Hostname(), port)
	}
	var d net.Dialer
	raw, err := d.DialContext(ctx, "tcp", host)
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(ctx, func() { raw.SetDeadline(time.Unix(1, 0)) })
	fail := func(err error) (*Conn, error) {
		stop()
		raw.Close()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, err
	}
	nc := raw
	var binding []byte
	if u.Scheme == "https" {
		cfg := trust.ClientConfig(o.Pins)
		verify := cfg.VerifyConnection
		cfg.VerifyConnection = func(cs tls.ConnectionState) error {
			if err := verify(cs); err != nil {
				return fmt.Errorf("%w: %w", ErrUntrusted, err)
			}
			return nil
		}
		tc := tls.Client(raw, cfg)
		if err := tc.HandshakeContext(ctx); err != nil {
			return fail(err)
		}
		cs := tc.ConnectionState()
		b, err := cs.ExportKeyingMaterial(BindingLabel, nil, BindingSize)
		if err != nil || len(b) != BindingSize {
			return fail(fmt.Errorf("the TLS connection gives no channel binding: %v", err))
		}
		nc, binding = tc, b
	}
	req, err := http.NewRequest(http.MethodGet, u.Scheme+"://"+u.Host+Path, nil)
	if err != nil {
		return fail(err)
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", Upgrade)
	req.Header.Set("Authorization", "Bearer "+token)
	if err := req.Write(nc); err != nil {
		return fail(err)
	}
	br := bufio.NewReader(nc)
	resp, err := http.ReadResponse(br, req)
	if err != nil {
		return fail(err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		resp.Body.Close()
		return fail(&UpgradeError{Status: resp.StatusCode, Body: strings.TrimSpace(string(b))})
	}
	if !strings.EqualFold(resp.Header.Get("Upgrade"), Upgrade) {
		return fail(fmt.Errorf("the server switched to %q, want %q", resp.Header.Get("Upgrade"), Upgrade))
	}
	nonce, err := hex.DecodeString(resp.Header.Get(NonceHeader))
	if err != nil || len(nonce) != NonceSize {
		return fail(fmt.Errorf("the server's upgrade reply has no %d-byte %s header", NonceSize, NonceHeader))
	}
	if !stop() {
		raw.Close()
		return nil, ctx.Err()
	}
	nc.SetDeadline(time.Time{})
	return &Conn{nc: nc, br: br, nonce: nonce, binding: binding}, nil
}

// UpgradeError is a refused upgrade: 401 for a bad token, for example.
type UpgradeError struct {
	Status int
	Body   string
}

func (e *UpgradeError) Error() string {
	return fmt.Sprintf("upgrade refused: %d %s: %s", e.Status, http.StatusText(e.Status), e.Body)
}

// ErrNotUpgrade is returned by Accept for a request that does not ask for nextgen-node/1. Accept
// has already answered it with 426.
var ErrNotUpgrade = errors.New("not a nextgen-node/1 upgrade")

// Accept is the server's side, called by the route after it has checked the token. It hijacks
// the connection, clears the deadlines the server set, writes 101 Switching Protocols, and reads
// frames through the hijacked reader, which may already hold the agent's first frame. Over TLS
// it keeps the connection's channel binding as this end computes it, read through r.TLS: the
// hello's proof is checked against it, never against anything the agent sends.
func Accept(w http.ResponseWriter, r *http.Request) (*Conn, error) {
	if !headerHas(r.Header, "Connection", "upgrade") || !strings.EqualFold(r.Header.Get("Upgrade"), Upgrade) {
		w.Header().Set("Upgrade", Upgrade)
		w.Header().Set("Connection", "Upgrade")
		http.Error(w, "this route speaks "+Upgrade+" only", http.StatusUpgradeRequired)
		return nil, ErrNotUpgrade
	}
	var binding []byte
	if r.TLS != nil {
		// r.TLS is a copy of the connection's state; the copy keeps the exporter.
		b, err := r.TLS.ExportKeyingMaterial(BindingLabel, nil, BindingSize)
		if err != nil || len(b) != BindingSize {
			// Fails closed: a TLS connection without its binding opens no session.
			http.Error(w, "this TLS connection gives no channel binding, so no node session opens on it", http.StatusInternalServerError)
			return nil, fmt.Errorf("the TLS connection gives no channel binding: %v", err)
		}
		binding = b
	}
	nc, rw, err := http.NewResponseController(w).Hijack()
	if err != nil {
		http.Error(w, "cannot take over the connection: "+err.Error(), http.StatusInternalServerError)
		return nil, err
	}
	nc.SetDeadline(time.Time{})
	nonce := newNonce()
	rw.Writer.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: " + Upgrade + "\r\n" + NonceHeader + ": " + hex.EncodeToString(nonce) + "\r\n\r\n")
	nc.SetWriteDeadline(time.Now().Add(WriteTimeout))
	if err := rw.Writer.Flush(); err != nil {
		abort(nc)
		return nil, err
	}
	return &Conn{nc: nc, br: rw.Reader, nonce: nonce, binding: binding}, nil
}

func headerHas(h http.Header, key, token string) bool {
	for _, v := range h.Values(key) {
		for _, t := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), token) {
				return true
			}
		}
	}
	return false
}
