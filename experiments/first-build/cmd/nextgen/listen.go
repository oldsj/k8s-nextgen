package main

import (
	"fmt"
	"net/netip"
)

// plainListen refuses a --listen address that is not a literal loopback IP and port
// (plans/node-link.md, decision 6): the plain listener carries every person's token, a node's
// token, secret values and certificate keys in the clear, so it is served only on this
// machine. A name is refused, localhost included, and so is a wildcard such as 0.0.0.0 or [::].
// An IPv4-mapped loopback form is loopback: Go binds it as IPv4. The server calls it before it
// opens or makes anything, so a refused start leaves no store directory behind.
func plainListen(addr string) error {
	ap, err := netip.ParseAddrPort(addr)
	if err == nil && ap.Addr().Unmap().IsLoopback() {
		return nil
	}
	return fmt.Errorf("--listen %s: plain HTTP is served only on a loopback IP and port (127.0.0.1:PORT or [::1]:PORT, written as an IP); serving beyond this machine is over TLS only: give --listen-tls IP:PORT for that, and keep --listen on loopback", addr)
}
