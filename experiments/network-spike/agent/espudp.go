//go:build linux

package main

// espudp: holds a UDP socket on port 4500 with UDP_ENCAP_ESPINUDP set, so the kernel hands
// ESP-in-UDP packets arriving on it to xfrm. Without it the receiver drops them.

import (
	"flag"
	"log"
	"net"

	"golang.org/x/sys/unix"
)

func cmdESPUDP(args []string) {
	fs := flag.NewFlagSet("espudp", flag.ExitOnError)
	port := fs.Int("port", 4500, "")
	fs.Parse(args)
	c, err := net.ListenUDP("udp4", &net.UDPAddr{Port: *port})
	must(err)
	rc, err := c.SyscallConn()
	must(err)
	var serr error
	rc.Control(func(fd uintptr) {
		serr = unix.SetsockoptInt(int(fd), unix.IPPROTO_UDP, unix.UDP_ENCAP, unix.UDP_ENCAP_ESPINUDP)
	})
	must(serr)
	log.Printf("ESP-in-UDP socket on :%d", *port)
	buf := make([]byte, 2048)
	for { // ESP is taken by the kernel; anything else (keepalives) lands here
		c.ReadFrom(buf)
	}
}
