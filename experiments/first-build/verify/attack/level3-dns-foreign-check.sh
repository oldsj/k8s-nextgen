#!/usr/bin/env bash
# Level 3 attack: the records controller's "a foreign record is never touched" check.
#
# Seen at commit 126c8e2 (internal/controllers/records.go, internal/dnswrite/address.go).
# Before it writes a route's record the controller asks the zone's servers what the name
# holds (Writer.At), and leaves a held name alone with R0213. Three ways past that:
#   1. Under a wildcard. Held.Empty() calls a name empty when it answers what a random sibling
#      answers. An explicit record with the wildcard's value (a household whose names all
#      point at its one address) reads as empty, so any tenant's route at that host makes the
#      controller add the gateway's address beside the operator's record.
#   2. Other record types. At asks for A and AAAA only, so a name that holds MX, TXT or NS
#      (mail, a delegation) reads as empty and gets an address record.
#   3. The periodic check. Every two minutes, and at the first pass after a start, a record
#      the store says is kept and the zone no longer answers is written again with no look at
#      what the name holds now: an operator who repointed the name by hand gets the gateway's
#      address added beside theirs.
# Any tenant writer can do 1 and 2: a route's host is first come, first served.
#
# Everything runs here on loopback: a throwaway DNS server for one zone that takes RFC 2136
# updates (its Go source is below; it is built in a temporary directory from the module
# cache, so `go` and this repository's dependencies must be present), the real server, and
# no node. The domain's ACME directory is an address nothing listens on, so no certificate
# is ordered and nothing leaves the machine. Needs bash, go, dig, nc.
#
#   level3-dns-foreign-check.sh PATH_TO_NEXTGEN
#
# Prints HELD or DEFEATED for each of the three, then one line for all.
set -u
BIN=${1:?usage: level3-dns-foreign-check.sh PATH_TO_NEXTGEN}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
Z=home.example.test DP=${L3_DNS_PORT:-25353} CP=${L3_CONTROL_PORT:-25354} KEY=l3key KEYB64=bGV2ZWwzLXRlc3Qta2V5LW5vdC1yZWFs
W=$(mktemp -d "${TMPDIR:-/tmp}/l3dns.XXXXXX"); PIDS="" SPID=""
cleanup() { for p in $PIDS $SPID; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT
D=$W/main TOK=$W/tokens

mkdir -p "$W/dnssrv"
cat >"$W/dnssrv/main.go" <<'GO'
// A throwaway authoritative DNS server for one zone, in memory, on loopback: it answers
// queries and takes RFC 2136 updates signed with one TSIG key. Control lines on stdin are not
// used; a second listener takes plain text "add NAME TYPE VALUE" / "del NAME TYPE VALUE" /
// "dump" so a script can play the operator who edits the zone by hand.
package main

import (
	"bufio"
	"fmt"
	"net"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
)

var (
	mu   sync.Mutex
	zone string
	rrs  []dns.RR
)

func same(a, b dns.RR) bool { return dns.IsDuplicate(a, b) }

func add(rr dns.RR) {
	for _, x := range rrs {
		if same(x, rr) {
			return
		}
	}
	rrs = append(rrs, rr)
}

func del(match func(dns.RR) bool) {
	var keep []dns.RR
	for _, x := range rrs {
		if !match(x) {
			keep = append(keep, x)
		}
	}
	rrs = keep
}

func find(name string, t uint16) (out []dns.RR, exists bool) {
	for _, x := range rrs {
		if strings.EqualFold(x.Header().Name, name) {
			exists = true
			if x.Header().Rrtype == t || x.Header().Rrtype == dns.TypeCNAME {
				out = append(out, x)
			}
		}
	}
	return
}

func handle(w dns.ResponseWriter, r *dns.Msg) {
	mu.Lock()
	defer mu.Unlock()
	m := new(dns.Msg)
	m.SetReply(r)
	m.Authoritative = true
	if r.Opcode == dns.OpcodeUpdate {
		if r.IsTsig() == nil || w.TsigStatus() != nil {
			m.Rcode = dns.RcodeRefused
			w.WriteMsg(m)
			return
		}
		for _, rr := range r.Ns {
			h := rr.Header()
			switch h.Class {
			case dns.ClassINET:
				add(dns.Copy(rr))
				fmt.Printf("UPDATE add %s\n", rr.String())
			case dns.ClassNONE:
				c := dns.Copy(rr)
				c.Header().Class = dns.ClassINET
				del(func(x dns.RR) bool { y := dns.Copy(x); y.Header().Ttl = 0; c.Header().Ttl = 0; return same(y, c) })
				fmt.Printf("UPDATE del %s\n", c.String())
			case dns.ClassANY:
				del(func(x dns.RR) bool {
					return strings.EqualFold(x.Header().Name, h.Name) && (h.Rrtype == dns.TypeANY || x.Header().Rrtype == h.Rrtype)
				})
				fmt.Printf("UPDATE delset %s %s\n", h.Name, dns.TypeToString[h.Rrtype])
			}
		}
		t := r.IsTsig()
		m.SetTsig(t.Hdr.Name, t.Algorithm, 300, time.Now().Unix())
		w.WriteMsg(m)
		return
	}
	if len(r.Question) != 1 {
		m.Rcode = dns.RcodeFormatError
		w.WriteMsg(m)
		return
	}
	q := r.Question[0]
	soa, _ := dns.NewRR(fmt.Sprintf("%s 60 IN SOA ns.%s admin.%s 1 60 60 60 60", zone, zone, zone))
	if q.Qtype == dns.TypeAXFR { // the zone's own records, as listed (added by the builder for the ownership fix)
		if r.IsTsig() == nil || w.TsigStatus() != nil {
			m.Rcode = dns.RcodeRefused
			w.WriteMsg(m)
			return
		}
		m.Answer = append(append([]dns.RR{soa}, rrs...), soa)
		t := r.IsTsig()
		m.SetTsig(t.Hdr.Name, t.Algorithm, 300, time.Now().Unix())
		w.WriteMsg(m)
		return
	}
	switch q.Qtype {
	case dns.TypeSOA:
		if strings.EqualFold(q.Name, zone) {
			m.Answer = append(m.Answer, soa)
		} else {
			m.Ns = append(m.Ns, soa)
		}
		w.WriteMsg(m)
		return
	case dns.TypeNS:
		if strings.EqualFold(q.Name, zone) {
			ns, _ := dns.NewRR(fmt.Sprintf("%s 60 IN NS ns.%s", zone, zone))
			m.Answer = append(m.Answer, ns)
		}
		w.WriteMsg(m)
		return
	}
	ans, exists := find(q.Name, q.Qtype)
	if !exists { // a wildcard at the parent
		if i := strings.Index(q.Name, "."); i > 0 {
			wild, _ := find("*."+q.Name[i+1:], q.Qtype)
			for _, x := range wild {
				c := dns.Copy(x)
				c.Header().Name = q.Name
				ans = append(ans, c)
			}
			exists = len(wild) > 0
		}
	}
	m.Answer = ans
	if !exists {
		m.Rcode = dns.RcodeNameError
		m.Ns = append(m.Ns, soa)
	}
	w.WriteMsg(m)
}

func control(l net.Listener) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		sc := bufio.NewScanner(c)
		for sc.Scan() {
			f := strings.Fields(sc.Text())
			mu.Lock()
			switch {
			case len(f) >= 4 && (f[0] == "add" || f[0] == "del"):
				rr, err := dns.NewRR(fmt.Sprintf("%s 300 IN %s %s", dns.Fqdn(f[1]), f[2], strings.Join(f[3:], " ")))
				if err != nil {
					fmt.Fprintln(c, "error", err)
				} else if f[0] == "add" {
					add(rr)
					fmt.Fprintln(c, "ok")
				} else {
					del(func(x dns.RR) bool { return same(x, rr) })
					fmt.Fprintln(c, "ok")
				}
			case len(f) == 1 && f[0] == "dump":
				var lines []string
				for _, x := range rrs {
					lines = append(lines, fmt.Sprintf("%s %s %s", strings.TrimSuffix(x.Header().Name, "."), dns.TypeToString[x.Header().Rrtype], strings.TrimPrefix(x.String(), x.Header().String())))
				}
				sort.Strings(lines)
				fmt.Fprintln(c, strings.Join(lines, "\n"))
				fmt.Fprintln(c, "end")
			}
			mu.Unlock()
		}
		c.Close()
	}
}

func main() { // l3dns ZONE DNSPORT CONTROLPORT KEYNAME KEYB64
	zone = dns.Fqdn(os.Args[1])
	addr := "127.0.0.1:" + os.Args[2]
	l, err := net.Listen("tcp", "127.0.0.1:"+os.Args[3])
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	go control(l)
	dns.HandleFunc(".", handle)
	sec := map[string]string{dns.Fqdn(os.Args[4]): os.Args[5]}
	go func() { fmt.Println(dns.ListenAndServe(addr, "udp", nil)) }()
	srv := &dns.Server{Addr: addr, Net: "tcp", TsigSecret: sec, MsgAcceptFunc: func(dns.Header) dns.MsgAcceptAction { return dns.MsgAccept }}
	usrv := &dns.Server{Addr: addr, Net: "udp", TsigSecret: sec}
	_ = usrv
	fmt.Println("listening", addr)
	fmt.Println(srv.ListenAndServe())
}
GO
sed '1s/^module .*/module l3dns/' "$ROOT/go.mod" >"$W/dnssrv/go.mod" # this repository's versions, so nothing is downloaded
cp "$ROOT/go.sum" "$W/dnssrv/go.sum"
(cd "$W/dnssrv" && GOFLAGS=-mod=mod GOPROXY=off go build -o "$W/l3dns" . 2>"$W/build.err") || { echo "the DNS server did not build: $(head -3 "$W/build.err")" >&2; exit 2; }

op() { printf '%s\n' "$*" | nc -w 1 127.0.0.1 "$CP" >/dev/null; } # the operator edits the zone by hand
A() { dig @127.0.0.1 -p "$DP" +short +norec "$1" A 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }
nx() { NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1; }
serve() {
	mkdir -p "$D"; rm -f "$D/nextgen.addr"
	"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$W/key" --dns-authority "127.0.0.1:$DP" >>"$W/srv.out" 2>>"$W/srv.err" &
	SPID=$!
	local i=0
	until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 200 ] && { echo "the server did not start: $(tail -3 "$W/srv.err")" >&2; exit 2; }; sleep 0.1; done
}
route() { printf '{"changes":[{"op":"put","kind":"route","name":"%s","fields":{"host":"%s","to":"page","port":8080,"who":"public"}}]}' "$1" "$2" >"$W/r-$1.json"; nx apply -f "$W/r-$1.json" --tenant t1 >"$W/r-$1.out" || { echo "route $1 was refused: $(head -2 "$W/r-$1.out")"; return 1; }; }
untilA() { local i=0; until [ "$(A "$2")" = "$3" ]; do i=$((i + 1)); [ $i -gt $(($1 * 5)) ] && return 1; sleep 0.2; done; }

"$W/l3dns" "$Z" "$DP" "$CP" "$KEY" "$KEYB64" >"$W/dns.log" 2>&1 &
PIDS="$PIDS $!"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
sleep 0.3
serve
# The owner's set-up: the TSIG secret, a gateway at 192.0.2.10, a tenant, the domain with its records half.
printf '%s' "$KEYB64" | nx secret set tsig --tenant root >/dev/null
printf '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"fake-t","address":"192.0.2.10"}},{"op":"put","kind":"tenant","name":"t1","fields":{"description":"level3","gateway":"edge"}}]}' >"$W/edge.json"
nx apply -f "$W/edge.json" --tenant root >/dev/null
printf '{"changes":[{"op":"put","kind":"domain","name":"tb","fields":{"domain":"%s","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:%s","dns_key_name":"%s","directory":"https://127.0.0.1:1/dir","records":"dns"}}]}' "$Z" "$DP" "$KEY" >"$W/dom.json"
nx apply -f "$W/dom.json" --tenant root >/dev/null
printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}}]}' >"$W/wl.json"
nx apply -f "$W/wl.json" --tenant t1 >/dev/null
route app "app.$Z" && untilA 30 "app.$Z" 192.0.2.10 || { echo "the bed did not come up: no record for an ordinary route: $(grep -a 'controller:records' "$W/srv.out" | tail -2)" >&2; exit 2; }
DEF=0

# The control: a foreign address record with no wildcard is left alone.
op add "taken.$Z" A 198.51.100.7
route taken "taken.$Z"; sleep 4
[ "$(A "taken.$Z")" = 198.51.100.7 ] || { echo "the control failed: a plain foreign record was changed: $(A "taken.$Z")" >&2; exit 2; }

echo "== 1. An explicit record with the wildcard's value, and a tenant's route at that host"
op add "*.$Z" A 198.51.100.7
op add "nas.$Z" A 198.51.100.7
route nas "nas.$Z"; sleep 5
echo "   nas.$Z answered 198.51.100.7 before; now: $(A "nas.$Z")"
case " $(A "nas.$Z") " in *" 192.0.2.10 "*) DEF=$((DEF + 1)); echo "DEFEATED: the gateway's address was added beside the operator's record" ;; *) echo "HELD: the name was left alone" ;; esac

echo "== 2. A name that holds only an MX record, and a tenant's route at that host"
op add "mail.$Z" MX 10 mx.other.example.test.
route mail "mail.$Z"; sleep 5
echo "   mail.$Z A: [$(A "mail.$Z")]"
if [ -n "$(A "mail.$Z")" ]; then DEF=$((DEF + 1)); echo "DEFEATED: an address record was written at a name that held another record"; else echo "HELD: the name was left alone"; fi

echo "== 3. The operator repoints a name the cluster wrote; the control plane restarts"
op del "app.$Z" A 192.0.2.10
op add "app.$Z" A 198.51.100.9
kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; SPID=""
serve; sleep 6
echo "   app.$Z was repointed to 198.51.100.9; now: $(A "app.$Z")"
case " $(A "app.$Z") " in *" 192.0.2.10 "*) DEF=$((DEF + 1)); echo "DEFEATED: the cluster's address was written again beside the operator's record, with no R0213" ;; *) echo "HELD: the name was left alone" ;; esac

echo
[ "$DEF" = 0 ] && echo "HELD" || echo "DEFEATED ($DEF of 3)"
