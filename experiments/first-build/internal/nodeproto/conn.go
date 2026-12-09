package nodeproto

import (
	"bufio"
	"context"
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
)

// Conn is one node connection after the upgrade. It is the only path to the protocol's bytes.
// Recv is for one reader; Send may be called from several goroutines.
type Conn struct {
	nc    net.Conn
	br    *bufio.Reader
	wmu   sync.Mutex
	nonce []byte
}

// Nonce is the connection's nonce from the upgrade, which the hello's proof signs.
func (c *Conn) Nonce() []byte { return c.nonce }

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
	c.nc.SetWriteDeadline(time.Now().Add(WriteTimeout))
	_, err = c.nc.Write(b)
	return err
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
		m.Report != nil, m.Ack != nil, m.Ping != nil} {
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
	}
	return ""
}

// LoopbackIP says whether host is a literal loopback IP: 127.0.0.0/8 or ::1, an IPv4-mapped
// form included. A name, localhost included, is not: what a name resolves to can change.
func LoopbackIP(host string) bool {
	a, err := netip.ParseAddr(host)
	return err == nil && a.Unmap().IsLoopback()
}

// CheckServer refuses a control plane URL this build will not dial: plain http:// to anything
// but a literal loopback IP, since what crosses a plain link (the node's token, secret values,
// certificate keys) would cross a network in the clear; and any other scheme, since TLS for a
// node's session is not built yet (plans/node-link.md, N0).
func CheckServer(server string) error {
	u, err := url.Parse(server)
	if err != nil {
		return err
	}
	if u.Scheme != "http" {
		return fmt.Errorf("%s: only http:// to a loopback IP is built for a node's session (TLS for it is not built yet)", server)
	}
	if !LoopbackIP(u.Hostname()) {
		return fmt.Errorf("%s: plain http:// is dialled only to a loopback IP (127.0.0.1 or [::1], written as an IP): beyond this machine the node's token and secret values would cross in the clear", server)
	}
	return nil
}

// Dial is the agent's side. It dials TCP itself and writes the upgrade request by hand, so the
// returned Conn keeps read deadlines on its own net.Conn. server is the control plane's base
// URL, "http://127.0.0.1:7070", refused by CheckServer before any connection. ctx bounds the
// dial and the upgrade only.
func Dial(ctx context.Context, server, token string) (*Conn, error) {
	if err := CheckServer(server); err != nil {
		return nil, err
	}
	u, err := url.Parse(server)
	if err != nil {
		return nil, err
	}
	host := u.Host
	if u.Port() == "" {
		host = net.JoinHostPort(u.Hostname(), "80")
	}
	var d net.Dialer
	nc, err := d.DialContext(ctx, "tcp", host)
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(ctx, func() { nc.SetDeadline(time.Unix(1, 0)) })
	fail := func(err error) (*Conn, error) {
		stop()
		nc.Close()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, err
	}
	req, err := http.NewRequest(http.MethodGet, "http://"+u.Host+Path, nil)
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
		nc.Close()
		return nil, ctx.Err()
	}
	nc.SetDeadline(time.Time{})
	return &Conn{nc: nc, br: br, nonce: nonce}, nil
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
// frames through the hijacked reader, which may already hold the agent's first frame.
func Accept(w http.ResponseWriter, r *http.Request) (*Conn, error) {
	if !headerHas(r.Header, "Connection", "upgrade") || !strings.EqualFold(r.Header.Get("Upgrade"), Upgrade) {
		w.Header().Set("Upgrade", Upgrade)
		w.Header().Set("Connection", "Upgrade")
		http.Error(w, "this route speaks "+Upgrade+" only", http.StatusUpgradeRequired)
		return nil, ErrNotUpgrade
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
		nc.Close()
		return nil, err
	}
	return &Conn{nc: nc, br: rw.Reader, nonce: nonce}, nil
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
