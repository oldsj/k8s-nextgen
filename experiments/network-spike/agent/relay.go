package main

// relay: an IPv4 alias for one declared dependency. Listens on the alias (IPv4) and dials the
// target's IPv6 address from the calling instance's own IPv6 address, so the target's allow list
// and the mesh's source check still see the caller.

import (
	"flag"
	"io"
	"log"
	"net"
	"net/netip"
	"strings"
)

func cmdRelay(args []string) {
	fs := flag.NewFlagSet("relay", flag.ExitOnError)
	listen := fs.String("listen", "100.64.255.1:5432", "alias address:port")
	target := fs.String("target", "", "[ipv6]:port")
	mapping := fs.String("map", "", "caller IPv4=IPv6 pairs, comma separated")
	fs.Parse(args)
	m := map[string]string{}
	for _, kv := range strings.Split(*mapping, ",") {
		if a, b, ok := strings.Cut(kv, "="); ok {
			m[a] = b
		}
	}
	ln, err := net.Listen("tcp4", *listen)
	must(err)
	log.Printf("relay %s -> %s", *listen, *target)
	for {
		c, err := ln.Accept()
		if err != nil {
			continue
		}
		go func(c net.Conn) {
			defer c.Close()
			src, _ := netip.ParseAddrPort(c.RemoteAddr().String())
			v6, ok := m[src.Addr().String()]
			if !ok {
				log.Printf("refused %s: no instance", src)
				return
			}
			d := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP(v6)}}
			u, err := d.Dial("tcp6", *target)
			if err != nil {
				log.Printf("dial %s from %s: %v", *target, v6, err)
				return
			}
			defer u.Close()
			done := make(chan struct{}, 2)
			go func() { io.Copy(u, c); u.(*net.TCPConn).CloseWrite(); done <- struct{}{} }()
			go func() { io.Copy(c, u); c.(*net.TCPConn).CloseWrite(); done <- struct{}{} }()
			<-done
			<-done
		}(c)
	}
}
