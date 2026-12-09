//go:build linux

package gateway

import (
	"bytes"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// Feed is the agent's end of the socket.
type Feed struct {
	uid  int
	ln   *net.UnixListener
	logf func(string, ...any)

	mu   sync.Mutex
	cur  []byte // the latest line; nil until the first Set
	subs map[chan struct{}]bool
}

// Listen makes the socket at path for the gateway's user uid and group gid.
func Listen(path string, uid, gid int, logf func(string, ...any)) (*Feed, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	_ = os.Remove(path)
	old := unix.Umask(0o177)
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	unix.Umask(old)
	if err != nil {
		return nil, err
	}
	if err := os.Chown(path, 0, gid); err == nil {
		err = os.Chmod(path, 0o660)
	}
	if err != nil {
		ln.Close()
		return nil, err
	}
	f := &Feed{uid: uid, ln: ln, logf: logf, subs: map[chan struct{}]bool{}}
	go f.accept()
	return f, nil
}

// Set replaces the snapshot; connected gateways get it if it changed.
func (f *Feed) Set(s *Snapshot) {
	b, err := json.Marshal(s)
	if err != nil {
		return
	}
	b = append(b, '\n')
	f.mu.Lock()
	defer f.mu.Unlock()
	if bytes.Equal(b, f.cur) {
		return
	}
	f.cur = b
	for c := range f.subs {
		select {
		case c <- struct{}{}:
		default:
		}
	}
}

func (f *Feed) accept() {
	for {
		c, err := f.ln.AcceptUnix()
		if err != nil {
			if !errors.Is(err, net.ErrClosed) {
				f.logf("gateway socket: %v", err)
			}
			return
		}
		uid, err := peerUID(c)
		if err != nil || (uid != 0 && uid != f.uid) {
			f.logf("gateway socket: refused a peer with uid %d (%v)", uid, err)
			c.Close()
			continue
		}
		go f.serve(c)
	}
}

func (f *Feed) serve(c *net.UnixConn) {
	defer c.Close()
	kick := make(chan struct{}, 1)
	kick <- struct{}{}
	f.mu.Lock()
	f.subs[kick] = true
	f.mu.Unlock()
	defer func() {
		f.mu.Lock()
		delete(f.subs, kick)
		f.mu.Unlock()
	}()
	done := make(chan struct{})
	go func() { // a read ends when the gateway goes; nothing is read
		var b [1]byte
		_, _ = c.Read(b[:])
		close(done)
	}()
	var sent []byte
	for {
		select {
		case <-done:
			return
		case <-kick:
		}
		f.mu.Lock()
		cur := f.cur
		f.mu.Unlock()
		if cur == nil || bytes.Equal(cur, sent) { // nothing known yet: the gateway keeps what it has
			continue
		}
		_ = c.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if _, err := c.Write(cur); err != nil {
			return
		}
		sent = cur
	}
}

// Close stops listening and removes the socket.
func (f *Feed) Close() {
	f.ln.Close()
}

func peerUID(c *net.UnixConn) (int, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return -1, err
	}
	var cred *unix.Ucred
	var cerr error
	if err := raw.Control(func(fd uintptr) {
		cred, cerr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return -1, err
	}
	if cerr != nil {
		return -1, cerr
	}
	return int(cred.Uid), nil
}
