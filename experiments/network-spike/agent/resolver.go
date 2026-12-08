package main

// resolver: a node-local DNS server that answers a name only for an instance that declares it.
// Policy is re-read from -deps on every query, so a change applies to the next query.
//   {"callers": {"<instance address>": ["ledger"]}, "names": {"ledger": {"aaaa": "...", "a": "100.64.255.1"}}}

import (
	"encoding/json"
	"flag"
	"log"
	"net"
	"net/netip"
	"os"
	"strings"

	"golang.org/x/net/dns/dnsmessage"
)

type depsFile struct {
	Callers map[string][]string `json:"callers"`
	Names   map[string]struct {
		AAAA string `json:"aaaa"`
		A    string `json:"a"`
	} `json:"names"`
}

func cmdResolver(args []string) {
	fs := flag.NewFlagSet("resolver", flag.ExitOnError)
	listen := fs.String("listen", "", "comma-separated addresses to listen on (port 53)")
	depsPath := fs.String("deps", "/tmp/deps.json", "")
	fs.Parse(args)
	for _, a := range strings.Split(*listen, ",") {
		pc, err := net.ListenPacket("udp", net.JoinHostPort(a, "53"))
		must(err)
		log.Printf("resolver on %s", pc.LocalAddr())
		go serveDNS(pc, *depsPath)
	}
	select {}
}

func serveDNS(pc net.PacketConn, depsPath string) {
	buf := make([]byte, 1500)
	for {
		n, from, err := pc.ReadFrom(buf)
		if err != nil {
			continue
		}
		var deps depsFile
		if b, err := os.ReadFile(depsPath); err == nil {
			json.Unmarshal(b, &deps)
		}
		src, _ := netip.ParseAddrPort(from.String())
		caller := src.Addr().Unmap().String()
		var p dnsmessage.Parser
		h, err := p.Start(buf[:n])
		if err != nil {
			continue
		}
		q, err := p.Question()
		if err != nil {
			continue
		}
		name := strings.TrimSuffix(strings.ToLower(q.Name.String()), ".")
		allowed := false
		for _, d := range deps.Callers[caller] {
			if d == name {
				allowed = true
			}
		}
		rec, known := deps.Names[name]
		rh := dnsmessage.Header{ID: h.ID, Response: true, Authoritative: true, RCode: dnsmessage.RCodeSuccess}
		if !allowed || !known {
			rh.RCode = dnsmessage.RCodeNameError
		}
		b := dnsmessage.NewBuilder(make([]byte, 0, 512), rh)
		b.StartQuestions()
		b.Question(q)
		b.StartAnswers()
		if allowed && known {
			hdr := dnsmessage.ResourceHeader{Name: q.Name, Class: dnsmessage.ClassINET, TTL: 5}
			switch q.Type {
			case dnsmessage.TypeAAAA:
				if a, err := netip.ParseAddr(rec.AAAA); err == nil {
					b.AAAAResource(hdr, dnsmessage.AAAAResource{AAAA: a.As16()})
				}
			case dnsmessage.TypeA:
				if a, err := netip.ParseAddr(rec.A); err == nil {
					b.AResource(hdr, dnsmessage.AResource{A: a.As4()})
				}
			}
		}
		out, err := b.Finish()
		if err != nil {
			continue
		}
		log.Printf("query %s %s from %s allowed=%v", q.Type, name, caller, allowed)
		pc.WriteTo(out, from)
	}
}
