package main

import (
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"sync"
	"sync/atomic"
	"syscall"
)

// debugTap is a TCP relay that records both directions of every connection it relays
// (plans/node-link.md, N0). It is a test hook: hidden, and refused without NEXTGEN_TEST_HOOKS=1.
//
// Connection N (from 1) is recorded in OUT.N.c2s (client to the address relayed to) and
// OUT.N.s2c (the other way), each written as the bytes pass, mode 0600. Each accepted
// connection prints `accepted N from PEER`, so a caller can count them; at SIGTERM or SIGINT
// it prints `accepted N connections in all` and exits 0.
func debugTap(args []string) int {
	fs := flag.NewFlagSet("debug tap", flag.ContinueOnError)
	listen := fs.String("listen", "", "where the tap listens, HOST:PORT (port 0 picks one)")
	to := fs.String("to", "", "where it relays each connection, HOST:PORT")
	out := fs.String("out", "", "the capture files' prefix")
	addrFile := fs.String("addr-file", "", "write the address listened on to this file once listening")
	fail := func(a ...any) int {
		fmt.Fprintln(os.Stderr, append([]any{"nextgen debug tap:"}, a...)...)
		return exitError
	}
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return fail("a test hook; it needs NEXTGEN_TEST_HOOKS=1")
	}
	if fs.Parse(args) != nil || fs.NArg() > 0 || *listen == "" || *to == "" || *out == "" {
		return fail("usage: nextgen debug tap --listen HOST:PORT --to HOST:PORT --out PREFIX [--addr-file F]")
	}
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		return fail(err)
	}
	if *addrFile != "" {
		tmp := *addrFile + ".tmp"
		if err := os.WriteFile(tmp, []byte(ln.Addr().String()+"\n"), 0o600); err != nil {
			return fail(err)
		}
		if err := os.Rename(tmp, *addrFile); err != nil {
			return fail(err)
		}
	}
	fmt.Printf("tap listening on %s, relaying to %s\n", ln.Addr(), *to)
	var n atomic.Int64
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-sig
		ln.Close()
	}()
	for {
		c, err := ln.Accept()
		if err != nil {
			break
		}
		i := n.Add(1)
		fmt.Printf("accepted %d from %s\n", i, c.RemoteAddr())
		go tapRelay(c, *to, fmt.Sprintf("%s.%d", *out, i))
	}
	fmt.Printf("accepted %d connections in all\n", n.Load())
	return exitOK
}

// tapRelay relays one connection to the address to, recording each direction.
func tapRelay(c net.Conn, to, prefix string) {
	defer c.Close()
	s, err := net.Dial("tcp", to)
	if err != nil {
		fmt.Printf("could not reach %s: %v\n", to, err)
		return
	}
	defer s.Close()
	var wg sync.WaitGroup
	copyDir := func(dst, src net.Conn, file string) {
		defer wg.Done()
		f, err := os.OpenFile(file, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			fmt.Printf("capture %s: %v\n", file, err)
			return
		}
		defer f.Close()
		io.Copy(dst, io.TeeReader(src, f))
		if tc, ok := dst.(*net.TCPConn); ok {
			tc.CloseWrite() // pass the half-close on
		} else {
			dst.Close()
		}
	}
	wg.Add(2)
	go copyDir(s, c, prefix+".c2s")
	go copyDir(c, s, prefix+".s2c")
	wg.Wait()
}
