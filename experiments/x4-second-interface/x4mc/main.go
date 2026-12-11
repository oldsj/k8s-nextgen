// x4mc: the small UDP tools of the x4 experiment. The same binary runs inside the sandbox and in
// the peer's namespace. Standard library only; linux.
//
//	x4mc echo   -port P [-name N] [-for D]                answer every datagram with what it saw
//	x4mc ask    -to HOST:PORT [-src ADDR] [-timeout D]    send one datagram, print the answer
//	x4mc listen -port P [-group G -if IFACE] [-v6] [-for D] [-tag T]
//	                                                      print what arrives, then a count
//	x4mc send   -to HOST:PORT [-if IFACE] [-src ADDR] [-n N] [-tag T]
//	                                                      send N datagrams; -if sets the
//	                                                      multicast interface, -src binds
//	x4mc ssdp-device -if IFACE [-name N] [-for D]         one NOTIFY, then answer M-SEARCH
//	x4mc ssdp-search -if IFACE [-timeout D]               M-SEARCH, print the answers
//
// Every line it prints that a check reads starts with a word in capitals: RECV, COUNT, SENT,
// REPLY, NOREPLY, MSEARCH, RESPONSE, NOTIFY, ERR.
package main

import (
	"context"
	"flag"
	"fmt"
	"net"
	"os"
	"strings"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: x4mc echo|ask|listen|send|ssdp-device|ssdp-search [flags]")
		os.Exit(2)
	}
	cmd, args := os.Args[1], os.Args[2:]
	var err error
	switch cmd {
	case "echo":
		err = echo(args)
	case "ask":
		err = ask(args)
	case "listen":
		err = listen(args)
	case "send":
		err = send(args)
	case "ssdp-device":
		err = ssdpDevice(args)
	case "ssdp-search":
		err = ssdpSearch(args)
	default:
		err = fmt.Errorf("unknown command %q", cmd)
	}
	if err != nil {
		fmt.Printf("ERR %v\n", err)
		os.Exit(1)
	}
}

func trunc(s string, n int) string {
	if len(s) > n {
		return s[:n]
	}
	return s
}

// sockopts returns a Control function for net.ListenConfig that sets SO_REUSEADDR and
// SO_REUSEPORT and, when ifi is not nil, the multicast interface, hop limit and broadcast.
func sockopts(v6 bool, ifi *net.Interface) func(network, address string, c syscall.RawConn) error {
	return func(network, address string, c syscall.RawConn) error {
		var serr error
		err := c.Control(func(fd uintptr) {
			s := int(fd)
			set := func(level, opt, v int) {
				if serr == nil {
					if e := syscall.SetsockoptInt(s, level, opt, v); e != nil {
						serr = fmt.Errorf("setsockopt %d/%d: %v", level, opt, e)
					}
				}
			}
			set(syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
			set(syscall.SOL_SOCKET, soReusePort, 1)
			if !v6 {
				set(syscall.SOL_SOCKET, syscall.SO_BROADCAST, 1)
				set(syscall.IPPROTO_IP, syscall.IP_MULTICAST_TTL, 255)
			} else {
				set(syscall.IPPROTO_IPV6, syscall.IPV6_MULTICAST_HOPS, 255)
			}
			if ifi == nil || serr != nil {
				return
			}
			if !v6 {
				m := &syscall.IPMreqn{Ifindex: int32(ifi.Index)}
				if e := syscall.SetsockoptIPMreqn(s, syscall.IPPROTO_IP, syscall.IP_MULTICAST_IF, m); e != nil {
					serr = fmt.Errorf("IP_MULTICAST_IF %s: %v", ifi.Name, e)
				}
			} else {
				set(syscall.IPPROTO_IPV6, syscall.IPV6_MULTICAST_IF, ifi.Index)
			}
		})
		if err != nil {
			return err
		}
		return serr
	}
}

func join(c *net.UDPConn, group net.IP, ifi *net.Interface) error {
	raw, err := c.SyscallConn()
	if err != nil {
		return err
	}
	var serr error
	err = raw.Control(func(fd uintptr) {
		if g4 := group.To4(); g4 != nil {
			m := &syscall.IPMreqn{Ifindex: int32(ifi.Index)}
			copy(m.Multiaddr[:], g4)
			serr = syscall.SetsockoptIPMreqn(int(fd), syscall.IPPROTO_IP, syscall.IP_ADD_MEMBERSHIP, m)
		} else {
			m := &syscall.IPv6Mreq{Interface: uint32(ifi.Index)}
			copy(m.Multiaddr[:], group.To16())
			serr = syscall.SetsockoptIPv6Mreq(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_JOIN_GROUP, m)
		}
	})
	if err != nil {
		return err
	}
	if serr != nil {
		return fmt.Errorf("join %s on %s: %v", group, ifi.Name, serr)
	}
	return nil
}

func iface(name string) (*net.Interface, error) {
	if name == "" {
		return nil, nil
	}
	return net.InterfaceByName(name)
}

func echo(args []string) error {
	fs := flag.NewFlagSet("echo", flag.ExitOnError)
	port := fs.Int("port", 7777, "port")
	dur := fs.Duration("for", 0, "stop after this long; 0: never")
	name := fs.String("name", "", "the name in each answer; empty: the host name")
	fs.Parse(args)
	host := *name
	if host == "" {
		host, _ = os.Hostname()
	}
	serve := func(network, addr string) error {
		c, err := net.ListenPacket(network, addr)
		if err != nil {
			return err
		}
		go func() {
			buf := make([]byte, 65535)
			for {
				n, from, err := c.ReadFrom(buf)
				if err != nil {
					return
				}
				msg := trunc(string(buf[:n]), 60)
				fmt.Printf("GOT from=%s msg=%q\n", from, msg)
				c.WriteTo([]byte(fmt.Sprintf("ECHO by=%s from=%s msg=%q", host, from, msg)), from)
			}
		}()
		return nil
	}
	if err := serve("udp4", fmt.Sprintf("0.0.0.0:%d", *port)); err != nil {
		return err
	}
	if err := serve("udp6", fmt.Sprintf("[::]:%d", *port)); err != nil {
		return err
	}
	if *dur > 0 {
		time.Sleep(*dur)
	} else {
		select {}
	}
	return nil
}

func ask(args []string) error {
	fs := flag.NewFlagSet("ask", flag.ExitOnError)
	to := fs.String("to", "", "HOST:PORT")
	src := fs.String("src", "", "source address")
	timeout := fs.Duration("timeout", 2*time.Second, "wait this long for the answer")
	tag := fs.String("tag", "ask", "text sent")
	fs.Parse(args)
	raddr, err := net.ResolveUDPAddr("udp", *to)
	if err != nil {
		return err
	}
	var laddr *net.UDPAddr
	if *src != "" {
		if laddr, err = net.ResolveUDPAddr("udp", net.JoinHostPort(*src, "0")); err != nil {
			return err
		}
	}
	c, err := net.DialUDP("udp", laddr, raddr)
	if err != nil {
		fmt.Printf("NOREPLY dial: %v\n", err)
		return nil
	}
	defer c.Close()
	if _, err := c.Write([]byte("X4 " + *tag)); err != nil {
		fmt.Printf("NOREPLY send: %v\n", err)
		return nil
	}
	c.SetReadDeadline(time.Now().Add(*timeout))
	buf := make([]byte, 65535)
	n, err := c.Read(buf)
	if err != nil {
		fmt.Printf("NOREPLY %v\n", err)
		return nil
	}
	fmt.Printf("REPLY local=%s %s\n", c.LocalAddr(), buf[:n])
	return nil
}

func listen(args []string) error {
	fs := flag.NewFlagSet("listen", flag.ExitOnError)
	port := fs.Int("port", 5353, "port")
	group := fs.String("group", "", "multicast group to join; empty: none")
	ifname := fs.String("if", "", "interface to join the group on")
	v6 := fs.Bool("v6", false, "IPv6 socket (implied by an IPv6 group)")
	dur := fs.Duration("for", 3*time.Second, "listen this long")
	tag := fs.String("tag", "", "count only datagrams that contain this")
	fs.Parse(args)
	var g net.IP
	if *group != "" {
		if g = net.ParseIP(*group); g == nil {
			return fmt.Errorf("bad group %q", *group)
		}
		*v6 = g.To4() == nil
	}
	network, addr := "udp4", fmt.Sprintf("0.0.0.0:%d", *port)
	if *v6 {
		network, addr = "udp6", fmt.Sprintf("[::]:%d", *port)
	}
	lc := net.ListenConfig{Control: sockopts(*v6, nil)}
	pc, err := lc.ListenPacket(context.Background(), network, addr)
	if err != nil {
		return err
	}
	c := pc.(*net.UDPConn)
	defer c.Close()
	if g != nil {
		ifi, err := iface(*ifname)
		if err != nil || ifi == nil {
			return fmt.Errorf("interface %q: %v", *ifname, err)
		}
		if err := join(c, g, ifi); err != nil {
			return err
		}
	}
	fmt.Printf("LISTENING %s %s group=%s if=%s\n", network, addr, *group, *ifname)
	c.SetReadDeadline(time.Now().Add(*dur))
	buf := make([]byte, 65535)
	count, other := 0, 0
	for {
		n, from, err := c.ReadFromUDP(buf)
		if err != nil {
			break
		}
		msg := string(buf[:n])
		if *tag != "" && !strings.Contains(msg, *tag) {
			other++
			continue
		}
		count++
		fmt.Printf("RECV from=%s len=%d msg=%q\n", from, n, trunc(strings.SplitN(msg, "\r\n", 2)[0], 60))
	}
	fmt.Printf("COUNT %d other=%d\n", count, other)
	return nil
}

func send(args []string) error {
	fs := flag.NewFlagSet("send", flag.ExitOnError)
	to := fs.String("to", "", "HOST:PORT")
	ifname := fs.String("if", "", "multicast interface; empty: not set")
	src := fs.String("src", "", "bind to this address")
	n := fs.Int("n", 3, "datagrams")
	tag := fs.String("tag", "x4", "text sent")
	fs.Parse(args)
	raddr, err := net.ResolveUDPAddr("udp", *to)
	if err != nil {
		return err
	}
	v6 := raddr.IP.To4() == nil
	ifi, err := iface(*ifname)
	if err != nil {
		return err
	}
	network, laddr := "udp4", "0.0.0.0:0"
	if v6 {
		network, laddr = "udp6", "[::]:0"
	}
	if *src != "" {
		laddr = net.JoinHostPort(*src, "0")
	}
	lc := net.ListenConfig{Control: sockopts(v6, ifi)}
	pc, err := lc.ListenPacket(context.Background(), network, laddr)
	if err != nil {
		return err
	}
	defer pc.Close()
	sent := 0
	var last error
	for i := 1; i <= *n; i++ {
		if _, err := pc.WriteTo([]byte(fmt.Sprintf("X4 %s seq=%d", *tag, i)), raddr); err != nil {
			last = err
		} else {
			sent++
		}
		time.Sleep(100 * time.Millisecond)
	}
	if last != nil {
		fmt.Printf("SENT %d from=%s err=%v\n", sent, pc.LocalAddr(), last)
	} else {
		fmt.Printf("SENT %d from=%s\n", sent, pc.LocalAddr())
	}
	return nil
}

// soReusePort is SO_REUSEPORT on linux; the syscall package does not name it.
const soReusePort = 15

var ssdpGroup = &net.UDPAddr{IP: net.IPv4(239, 255, 255, 250), Port: 1900}

func ifaceIPv4(ifi *net.Interface) string {
	addrs, _ := ifi.Addrs()
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok && n.IP.To4() != nil {
			return n.IP.String()
		}
	}
	return "0.0.0.0"
}

func ssdpDevice(args []string) error {
	fs := flag.NewFlagSet("ssdp-device", flag.ExitOnError)
	ifname := fs.String("if", "", "interface")
	name := fs.String("name", "x4", "device name")
	dur := fs.Duration("for", 10*time.Second, "answer this long")
	fs.Parse(args)
	ifi, err := iface(*ifname)
	if err != nil || ifi == nil {
		return fmt.Errorf("interface %q: %v", *ifname, err)
	}
	me := ifaceIPv4(ifi)
	lc := net.ListenConfig{Control: sockopts(false, ifi)}
	pc, err := lc.ListenPacket(context.Background(), "udp4", "0.0.0.0:1900")
	if err != nil {
		return err
	}
	c := pc.(*net.UDPConn)
	defer c.Close()
	if err := join(c, ssdpGroup.IP, ifi); err != nil {
		return err
	}
	usn := "uuid:x4-" + *name + "::urn:x4:device:test:1"
	loc := "http://" + me + ":8080/" + *name + ".xml"
	notify := "NOTIFY * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nCACHE-CONTROL: max-age=1800\r\nLOCATION: " + loc +
		"\r\nNT: urn:x4:device:test:1\r\nNTS: ssdp:alive\r\nSERVER: linux UPnP/1.1 x4mc/1\r\nUSN: " + usn + "\r\n\r\n"
	if _, err := c.WriteToUDP([]byte(notify), ssdpGroup); err != nil {
		fmt.Printf("ERR notify: %v\n", err)
	} else {
		fmt.Printf("NOTIFIED location=%s\n", loc)
	}
	c.SetReadDeadline(time.Now().Add(*dur))
	buf := make([]byte, 65535)
	for {
		n, from, err := c.ReadFromUDP(buf)
		if err != nil {
			break
		}
		msg := string(buf[:n])
		switch {
		case strings.HasPrefix(msg, "M-SEARCH"):
			fmt.Printf("MSEARCH from=%s\n", from)
			resp := "HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nEXT:\r\nLOCATION: " + loc +
				"\r\nSERVER: linux UPnP/1.1 x4mc/1\r\nST: urn:x4:device:test:1\r\nUSN: " + usn + "\r\n\r\n"
			if _, err := c.WriteToUDP([]byte(resp), from); err != nil {
				fmt.Printf("ERR reply to %s: %v\n", from, err)
			}
		case strings.HasPrefix(msg, "NOTIFY"):
			fmt.Printf("NOTIFY from=%s\n", from)
		}
	}
	return nil
}

func ssdpSearch(args []string) error {
	fs := flag.NewFlagSet("ssdp-search", flag.ExitOnError)
	ifname := fs.String("if", "", "interface")
	timeout := fs.Duration("timeout", 3*time.Second, "wait this long for answers")
	fs.Parse(args)
	ifi, err := iface(*ifname)
	if err != nil || ifi == nil {
		return fmt.Errorf("interface %q: %v", *ifname, err)
	}
	lc := net.ListenConfig{Control: sockopts(false, ifi)}
	pc, err := lc.ListenPacket(context.Background(), "udp4", "0.0.0.0:0")
	if err != nil {
		return err
	}
	c := pc.(*net.UDPConn)
	defer c.Close()
	q := "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n"
	for i := 0; i < 2; i++ {
		if _, err := c.WriteToUDP([]byte(q), ssdpGroup); err != nil {
			return fmt.Errorf("send M-SEARCH: %v", err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	fmt.Printf("SEARCHED from=%s\n", c.LocalAddr())
	c.SetReadDeadline(time.Now().Add(*timeout))
	buf := make([]byte, 65535)
	count := 0
	for {
		n, from, err := c.ReadFromUDP(buf)
		if err != nil {
			break
		}
		loc := ""
		for _, l := range strings.Split(string(buf[:n]), "\r\n") {
			if strings.HasPrefix(strings.ToUpper(l), "LOCATION:") {
				loc = strings.TrimSpace(l[len("LOCATION:"):])
			}
		}
		count++
		fmt.Printf("RESPONSE from=%s location=%s\n", from, loc)
	}
	fmt.Printf("COUNT %d\n", count)
	return nil
}
