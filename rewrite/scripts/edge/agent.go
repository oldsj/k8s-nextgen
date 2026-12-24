package main

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"slices"
	"sync"
	"syscall"
	"time"
)

// The agent's side of the socket: the messages of ng-nodeproto's local.rs, fields in their order.

type gateway struct {
	ID      string `json:"id"`
	Address string `json:"address"`
	Root    *string `json:"root"` // no domain here has its certificates from the cluster
}

type backend struct {
	Instance string `json:"instance"`
	Address  string `json:"address"`
}

type route struct {
	ID          string    `json:"id"`
	Gateway     string    `json:"gateway"`
	Host        string    `json:"host"`
	Who         any       `json:"who"`
	Certificate *string   `json:"certificate"`
	Port        int       `json:"port"`
	Backends    []backend `json:"backends"`
}

type certificate struct {
	ID    string   `json:"id"`
	Chain []string `json:"chain"`
	Key   string   `json:"key"`
}

type signInKey struct {
	Version int    `json:"version"`
	Key     string `json:"key"`
}

type signIn struct {
	Gateway     string      `json:"gateway"`
	Host        string      `json:"host"`
	Certificate *string     `json:"certificate"`
	Keys        []signInKey `json:"keys"`
	Provider    *struct{}   `json:"provider"`
}

type liveSignIn struct {
	ID      string    `json:"id"`
	Person  string    `json:"person"`
	Name    string    `json:"name"`
	Vouched *struct{} `json:"vouched"`
	Groups  []string  `json:"groups"`
	EndsMs  int64     `json:"ends_ms"`
	Code    admitted  `json:"code"`
}

type admitted struct {
	Code   string `json:"code"`
	EndsMs int64  `json:"ends_ms"`
}

type fromEdge struct {
	Gateways []struct {
		Gateway string          `json:"gateway"`
		Phase   json.RawMessage `json:"phase"`
	} `json:"gateways"`
	SignedOut []string `json:"signed_out"`
}

func newID() string {
	var b [16]byte
	rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

type key struct{ kind, id string }

// agent holds the state one edge must serve, and says it from nothing to each connection.
type agent struct {
	path    string
	ln      *net.UnixListener
	address string // this edge's own, for the gateway it shares with another

	mu      sync.Mutex
	conn    *net.UnixConn
	order   []key
	items   map[key]any
	ready   []string
	sockets map[string][]*os.File
	give    bool // whether the next connection gets the sockets
	said    fromEdge
	news    chan struct{} // closed and made again at each thing said
	onEnd   func(ids []string)
}

func newAgent(path, address string, uid int) (*agent, error) {
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err := os.Chown(path, uid, uid); err != nil {
		return nil, err
	}
	a := &agent{path: path, ln: ln, address: address, items: map[key]any{}, sockets: map[string][]*os.File{}, give: true, news: make(chan struct{})}
	go a.accept()
	return a, nil
}

func (a *agent) accept() {
	for {
		c, err := a.ln.AcceptUnix()
		if err != nil {
			return
		}
		a.mu.Lock()
		if a.conn != nil {
			a.conn.Close()
		}
		a.conn, a.said = c, fromEdge{}
		for _, k := range a.order {
			a.put(k)
		}
		a.send("Act")
		a.send(map[string]any{"Ready": a.ready})
		a.mu.Unlock()
		go a.read(c)
	}
}

func (a *agent) read(c *net.UnixConn) {
	for {
		var n [4]byte
		if _, err := io.ReadFull(c, n[:]); err != nil {
			return
		}
		b := make([]byte, binary.BigEndian.Uint32(n[:]))
		if _, err := io.ReadFull(c, b); err != nil {
			return
		}
		var m struct{ Says *fromEdge }
		if err := json.Unmarshal(b, &m); err != nil || m.Says == nil {
			fmt.Println("FAIL  the edge said what the agent cannot read:", err)
			return
		}
		a.mu.Lock()
		f := *m.Says
		a.said = f
		close(a.news)
		a.news = make(chan struct{})
		end := a.onEnd
		a.mu.Unlock()
		if len(f.SignedOut) > 0 && end != nil {
			end(f.SignedOut)
		}
	}
}

// frame is a message as the edge takes it: no space, and nothing escaped that need not be.
func frame(m any) []byte {
	var b bytes.Buffer
	b.Write(make([]byte, 4))
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false)
	if err := e.Encode(m); err != nil {
		panic(err)
	}
	out := b.Bytes()[:b.Len()-1]
	binary.BigEndian.PutUint32(out, uint32(len(out)-4))
	return out
}

func (a *agent) send(m any, files ...*os.File) {
	if a.conn == nil {
		return
	}
	var oob []byte
	if len(files) > 0 {
		fds := make([]int, len(files))
		for i, f := range files {
			fds[i] = int(f.Fd())
		}
		oob = syscall.UnixRights(fds...)
	}
	b := frame(m)
	a.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	n, _, err := a.conn.WriteMsgUnix(b, oob, nil)
	if err == nil && n < len(b) {
		_, err = a.conn.Write(b[n:])
	}
	if err != nil {
		a.conn.Close()
		a.conn = nil
	}
}

func (a *agent) put(k key) {
	var files []*os.File
	if k.kind == "Gateway" && a.give {
		files = a.sockets[k.id]
	}
	a.send(map[string]any{"Put": map[string]any{k.kind: a.items[k]}}, files...)
}

// listen opens a gateway's two sockets, as the agent does before the edge is there.
func (a *agent) listen(id, address string) error {
	var files []*os.File
	for _, port := range []string{"443", "80"} {
		ln, err := net.Listen("tcp", net.JoinHostPort(address, port))
		if err != nil {
			return err
		}
		f, err := ln.(*net.TCPListener).File()
		if err != nil {
			return err
		}
		files = append(files, f)
	}
	a.mu.Lock()
	a.sockets[id] = files
	a.mu.Unlock()
	return nil
}

type change struct {
	k    key
	item any // nil: dropped
}

func with(kind, id string, item any) change { return change{key{kind, id}, item} }

// apply sends changes and Act, and says when they were written.
func (a *agent) apply(changes ...change) time.Time {
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, c := range changes {
		if c.item == nil {
			delete(a.items, c.k)
			a.order = slices.DeleteFunc(a.order, func(k key) bool { return k == c.k })
			a.send(map[string]any{"Drop": map[string]any{c.k.kind: c.k.id}})
			continue
		}
		if g, ok := c.item.(gateway); ok && a.address != "" && g.Address == "" {
			g.Address = a.address
			c.item = g
		}
		if _, there := a.items[c.k]; !there {
			a.order = append(a.order, c.k)
		}
		a.items[c.k] = c.item
		a.put(c.k)
	}
	a.send("Act")
	return time.Now()
}

func (a *agent) answers(ids ...string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.ready = ids
	a.send(map[string]any{"Ready": ids})
}

// until waits for the edge to have said something that holds.
func (a *agent) until(holds func(fromEdge) bool) error {
	end := time.After(5 * time.Second)
	for {
		a.mu.Lock()
		said, news := a.said, a.news
		a.mu.Unlock()
		if holds(said) {
			return nil
		}
		select {
		case <-news:
		case <-end:
			return fmt.Errorf("after 5 s the edge had said %+v", said)
		}
	}
}

// serving waits until every gateway is.
func (a *agent) serving() error {
	return a.until(func(f fromEdge) bool {
		for _, g := range f.Gateways {
			if string(g.Phase) != `"Serving"` {
				return false
			}
		}
		return len(f.Gateways) > 0
	})
}

func (a *agent) hangUp(give bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.give = give
	a.said = fromEdge{}
	if a.conn != nil {
		a.conn.Close()
		a.conn = nil
	}
}
