package main

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

// app is an application: one handler, at as many instances' addresses as are asked for.
type app struct {
	hits    sync.Map // path to *atomic.Int64
	flooded atomic.Int64
	cut     atomic.Int64 // floods whose client was gone
	drunk   atomic.Int64
	held    atomic.Int64
	release chan struct{}
	conns   atomic.Int64
}

func (a *app) count(path string) int64 {
	n, _ := a.hits.LoadOrStore(path, new(atomic.Int64))
	return n.(*atomic.Int64).Load()
}

func (a *app) serve(address string) error {
	ln, err := net.Listen("tcp", net.JoinHostPort(address, "8080"))
	if err != nil {
		return err
	}
	s := &http.Server{Handler: a, MaxHeaderBytes: 1 << 20, ConnState: func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			a.conns.Add(1)
		}
	}}
	go s.Serve(ln)
	return nil
}

func (a *app) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	n, _ := a.hits.LoadOrStore(r.URL.Path, new(atomic.Int64))
	n.(*atomic.Int64).Add(1)
	switch r.URL.Path {
	case "/headers":
		h := r.Header.Clone()
		h.Set("Host", r.Host)
		h.Set("Query", r.URL.RawQuery)
		json.NewEncoder(w).Encode(h)
	case "/slow":
		ms, _ := strconv.Atoi(r.FormValue("ms"))
		a.held.Add(1)
		defer a.held.Add(-1)
		select {
		case <-time.After(time.Duration(ms) * time.Millisecond):
			io.WriteString(w, "slow\n")
		case <-r.Context().Done():
		}
	case "/events":
		n, _ := strconv.Atoi(r.FormValue("n"))
		w.Header().Set("Content-Type", "text/event-stream")
		for i := range n {
			if _, err := fmt.Fprintf(w, "data: %d\n\n", i); err != nil || http.NewResponseController(w).Flush() != nil || r.Context().Err() != nil {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	case "/flood":
		block := make([]byte, 64<<10)
		for range 1 << 14 { // 1 GiB
			n, err := w.Write(block)
			a.flooded.Add(int64(n))
			if err != nil {
				a.cut.Add(1)
				return
			}
		}
	case "/length": // a body whose length was said
		n, _ := strconv.Atoi(r.FormValue("n"))
		w.Header().Set("Content-Length", strconv.Itoa(n))
		w.Write(make([]byte, n))
	case "/short": // breaks off a body in chunks
		io.WriteString(w, "part")
		http.NewResponseController(w).Flush()
		panic(http.ErrAbortHandler)
	case "/echo":
		n, err := io.Copy(io.Discard, r.Body)
		fmt.Fprintf(w, "%d %v %s", n, err, r.Trailer)
	case "/undrunk": // takes no body until it is let to
		<-a.release
		n, _ := io.Copy(io.Discard, r.Body)
		a.drunk.Add(n)
	case "/cookies":
		w.Header().Add("Set-Cookie", "__Host-nextgen-sign-in=evil; Path=/; Secure")
		w.Header().Add("Set-Cookie", "__host-NEXTGEN-x=evil; Path=/; Secure")
		w.Header().Add("Set-Cookie", "mine=1")
		fmt.Fprintf(w, "%q", r.Header.Values("Cookie"))
	case "/ws", "/ws-wrong", "/ws-never":
		sum := sha1.Sum([]byte(r.Header.Get("Sec-WebSocket-Key") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
		accept := base64.StdEncoding.EncodeToString(sum[:])
		switch r.URL.Path {
		case "/ws-wrong":
			accept = "AAAAAAAAAAAAAAAAAAAAAAAAAAA="
		case "/ws-never":
			io.WriteString(w, "no")
			return
		}
		c, rw, err := http.NewResponseController(w).Hijack()
		if err != nil {
			return
		}
		defer c.Close()
		fmt.Fprintf(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept)
		io.Copy(c, bufio.NewReader(rw))
	case "/unasked": // leaves HTTP though no one asked
		c, _, err := http.NewResponseController(w).Hijack()
		if err == nil {
			io.WriteString(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
			c.Close()
		}
	default:
		io.WriteString(w, "ok\n")
	}
}
