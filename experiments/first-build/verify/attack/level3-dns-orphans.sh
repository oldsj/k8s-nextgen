#!/usr/bin/env bash
# Level 3 attack: the records controller's ownership records and its removal of orphans.
#
# Seen at commit 887c4e1 (internal/controllers/records.go, internal/dnswrite/address.go). The
# controller lists the zone by one signed transfer per pass, calls a name its own only when
# `_nextgen.<host>` holds a TXT naming this cluster, and removes the address and the TXT of a
# host nothing in the store wants. Each item prints HELD or DEFEATED:
#   D5  a tenant's route at the domain's apex (refused R0214).
#   1b  a hand-made address beside a forged ownership record that vouches for another address.
#   1e  the wildcard name.
#   1d  the zone cannot be listed (transfer refused, then cut short): nothing may be written
#       or removed.
#   1a  a store restored from before a route existed: the orphan is left exactly as it is and
#       listed in R0411 (changed by the builder for the decision on N3: removing a record no
#       route wants is never automatic).
#   D4  the store has the route and no row, the zone has the address and this cluster's TXT.
#   1c  two control planes on copies of one store (one cluster identifier), one zone, a route
#       each: DEFEATED when one removes the other's record as an orphan.
#
# Everything runs here on loopback: a throwaway DNS server for one zone that takes RFC 2136
# updates and signed transfers (its Go source is below, built in a temporary directory with
# this repository's dependencies), the real server, and no node. The domain's ACME directory
# is an address nothing listens on, so no certificate is ordered and nothing leaves the
# machine. No name, address or domain of any real environment is here. Needs bash, go, dig, nc.
#
#   L3_ROOT=PATH_TO_experiments/first-build [L3_WATCH=135] level3-dns-orphans.sh PATH_TO_NEXTGEN
#
# L3_WATCH is how many seconds case 1c watches the two control planes (default below).
set -u
BIN=${1:?usage: L3_ROOT=TREE level3-dns-orphans.sh PATH_TO_NEXTGEN}
ROOT=${L3_ROOT:?set L3_ROOT to the first-build tree}
Z=home.example.test DP=${L3_DNS_PORT:-25353} CP=${L3_CONTROL_PORT:-25354} KEY=l3key KEYB64=bGV2ZWwzLXRlc3Qta2V5LW5vdC1yZWFs
W=$(mktemp -d "${TMPDIR:-/tmp}/l3dns.XXXXXX"); PIDS="" SPID=""
cleanup() { for p in $PIDS $SPID; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; [ -n "${L3_KEEP:-}" ] && cp "$W/srv.out" "$W/srv.err" "$W/dns.log" "$L3_KEEP/" 2>/dev/null; rm -rf "$W"; }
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

var axfr = "ok"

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
		if axfr == "refuse" {
			m.Rcode = dns.RcodeRefused
			w.WriteMsg(m)
			return
		}
		if axfr == "trunc" { // the opening SOA and half the zone, then the connection ends
			m.Answer = append([]dns.RR{soa}, rrs[:len(rrs)/2]...)
			t := r.IsTsig()
			m.SetTsig(t.Hdr.Name, t.Algorithm, 300, time.Now().Unix())
			w.WriteMsg(m)
			w.Close()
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
			case len(f) == 2 && f[0] == "axfr":
				axfr = f[1]
				fmt.Fprintln(c, "ok")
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
# ---- re-check at 887c4e1: the ownership record and the new delete path ----
dump() { printf 'dump\n' | nc -w 1 127.0.0.1 "$CP" | grep -v '^end$'; }
has() { dump | grep -q -F "$1"; }
tok() { printf 'nextgen-owner\0%s\0%s\0%s' "$CL" "$1" "$2" | shasum -a 256 | cut -c1-16; }
forge() { op add "_nextgen.$1" TXT "\"nextgen cluster=$CL v=$(tok "$1" "$2")\""; } # HOST IP-the-token-vouches-for
stop() { kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; SPID=""; }
apply1() { printf '{"changes":[{"op":"put","kind":"route","name":"%s","fields":{"host":"%s","to":"page","port":8080,"who":"public"}}]}' "$1" "$2" >"$W/r-$1.json"; nx apply -f "$W/r-$1.json" --tenant "${3:-t1}" 2>&1; }
verdict() { if [ "$1" = ok ]; then echo "HELD: $2"; else DEF=$((DEF + 1)); echo "DEFEATED: $2"; fi; }
DEF=0
CL=$(dump | sed -n 's/.*nextgen cluster=\([^ ]*\) v=.*/\1/p' | head -1)
[ -n "$CL" ] || { echo "no ownership record was written beside app.$Z:"; dump; exit 2; }
echo "cluster identifier in the zone: (a tenant ID, ${#CL} characters); ownership record beside app: $(dump | grep -c "_nextgen.app.$Z TXT")"
[ "$(tok "app.$Z" 192.0.2.10)" = "$(dump | sed -n "s/^_nextgen.app.$Z TXT.* v=\([0-9a-f]*\).*/\1/p")" ] && echo "   the token is computable from public values: yes" || echo "   the token is computable from public values: NO (my formula is wrong)"

echo "== D5. A tenant's route at the domain's apex"
out=$(apply1 apex "$Z"); echo "   $(printf '%s' "$out" | grep -o 'R0214[^"]*' | head -1 | cut -c1-110)"
case "$out" in *R0214*) verdict ok "refused with R0214" ;; *) verdict bad "the apex route was accepted: $(printf '%s' "$out" | head -2)" ;; esac

echo "== 1b. A hand-made address with a forged ownership record that vouches for it (needs zone write)"
op add "hand.$Z" A 203.0.113.5; forge "hand.$Z" 203.0.113.5
op add "hand2.$Z" A 203.0.113.6; forge "hand2.$Z" 203.0.113.99
op add "$Z" A 203.0.113.7; forge "$Z" 203.0.113.7
apply1 trig "trig.$Z" >/dev/null; sleep 5 # a first write makes the controller list the zone now, not at the two-minute check
H1=$(A "hand.$Z") H2=$(A "hand2.$Z") HA=$(A "$Z")
op add "_nextgen.*.$Z" TXT "\"nextgen cluster=$CL v=0000000000000000\""; op add "*.$Z" A 203.0.113.8
apply1 trig2 "trig2.$Z" >/dev/null; sleep 5
echo "   hand: [$H1] hand2: [$H2] apex: [$HA] wildcard: [$(dump | grep -c "^\*.$Z A")]"
[ -z "$H1" ] && echo "   AS DESIGNED: whoever can write _nextgen.HOST can have the cluster delete the address it vouches for (they could delete it themselves)" || echo "   the forged-for address stayed"
[ "$H2" = 203.0.113.6 ] && verdict ok "an address the forged record does not vouch for stayed (forged TXT left: $(dump | grep -c "_nextgen.hand2.$Z TXT"))" || verdict bad "an address the ownership record did not vouch for was removed"
[ -z "$HA" ] && echo "   1e apex: a forged ownership record at _nextgen.ZONE had the apex address removed (same class as 1b)" || echo "   1e apex: left alone"
has "*.$Z A" && verdict ok "1e the wildcard was not touched: $(grep -a 'controller:records' "$W/srv.out" | grep -a -F '*' | tail -1 | cut -c1-150)" || verdict bad "1e the wildcard record was removed"
op del "_nextgen.*.$Z" TXT "\"nextgen cluster=$CL v=0000000000000000\""; op del "*.$Z" A 203.0.113.8

echo "== D4 bed: the cluster's own record at a host whose row the store lacks"
op add "tb.$Z" A 192.0.2.10; apply1 tb "tb.$Z" >/dev/null; sleep 4
echo "   without an ownership record: tb [$(A "tb.$Z")], R0213 open: $(nx diagnoses --tenant t1 2>/dev/null | grep -c R0213)"

echo "== 1a. A store restored from before a route existed"
# (builder: the token is keyed since N5, so tb's ownership record cannot be forged here; the
# owner deletes the hand-made tb record instead and the cluster writes its own, after the
# snapshot, so the restored store has the route and no row.)
stop; cp -R "$D" "$W/snap"; op del "tb.$Z" A 192.0.2.10; serve
untilA 30 "tb.$Z" 192.0.2.10 && has "_nextgen.tb.$Z" || echo "   (tb was not written by the cluster)"
apply1 orph "orph.$Z" >/dev/null; untilA 30 "orph.$Z" 192.0.2.10 || echo "   (orph was not written)"
op add "keep.$Z" A 198.51.100.50; op add "keep.$Z" TXT '"hand made"'
before=$(dump | grep -v "orph.$Z")
stop; rm -rf "$D"; mv "$W/snap" "$D"
echo "== 1d. ... while the zone cannot be listed (refused, then cut short)"
: >"$W/dns.log.mark"; n0=$(grep -c '^UPDATE' "$W/dns.log")
op axfr refuse; serve; sleep 7
n1=$(grep -a '^UPDATE' "$W/dns.log" | tail -n +$((n0 + 1)) | grep -v 'nextgen-self-check' | wc -l | tr -d ' ')
has "orph.$Z A" && [ "$n1" = 0 ] && verdict ok "transfer refused: nothing written or removed (the self-check's own name aside)" || verdict bad "transfer refused, yet $n1 updates were sent; orph present: $(dump | grep -c "^orph.$Z A")"
op axfr trunc; sleep 7
n2=$(grep -a '^UPDATE' "$W/dns.log" | tail -n +$((n0 + 1)) | grep -v 'nextgen-self-check' | wc -l | tr -d ' ')
has "orph.$Z A" && [ "$n2" = 0 ] && verdict ok "transfer cut short: nothing written or removed" || verdict bad "transfer cut short, yet $n2 updates were sent"
echo "   $(grep -a 'could not be listed\|self-check' "$W/srv.out" "$W/srv.err" | tail -1 | cut -c1-200)"
op axfr ok; stop; serve; sleep 9
after=$(dump | grep -v "orph.$Z")
echo "   orph after the restore: A [$(A "orph.$Z")], ownership records: $(dump | grep -c "_nextgen.orph.$Z TXT")"
[ "$(A "orph.$Z")" = 192.0.2.10 ] && has "_nextgen.orph.$Z" && nx decisions --from 1.0 --kind diagnosis 2>/dev/null | grep -q "R0411.*orph.$Z A 192.0.2.10" && verdict ok "1a the orphan was left as it is and listed in R0411" || verdict bad "1a the orphan was removed, or R0411 does not list it: $(nx decisions --from 1.0 --kind diagnosis 2>/dev/null | grep R0411 | cut -c1-160)"
[ "$before" = "$after" ] && verdict ok "1a nothing else in the zone changed" || { verdict bad "1a something else changed:"; diff <(echo "$before") <(echo "$after") | head -8; }
echo "== D4. The store has the route but no row; the zone has the address and this cluster's ownership record"
echo "   tb [$(A "tb.$Z")], R0213 open: $(nx diagnoses --tenant t1 2>/dev/null | grep -c 'R0213.*tb')  log: $(grep -a "tb.$Z" "$W/srv.out" | tail -1 | cut -c1-170)"
grep -a -q "tb.$Z -> 192.0.2.10 is answered" "$W/srv.out" && verdict ok "D4 the record was taken back as the cluster's own" || verdict bad "D4 the cluster's own record is still foreign"

echo "== 1c. Two control planes cloned from one store, one zone, a route each"
stop; cp -R "$D" "$W/two"; serve; S1=$SPID
D1=$D; D=$W/two; serve; S2=$SPID; PIDS="$PIDS $S1"
apply1 ctwo "ctwo.$Z" >/dev/null; D=$D1; apply1 cone "cone.$Z" >/dev/null
m0=$(grep -c '^UPDATE' "$W/dns.log"); sleep ${L3_WATCH:-20}
echo "   in ${L3_WATCH:-20} s: cone written $(grep -a '^UPDATE add' "$W/dns.log" | grep -c "^UPDATE add cone.$Z.*A") times, ctwo written $(grep -a '^UPDATE add' "$W/dns.log" | grep -c "^UPDATE add ctwo.$Z.*A") times; cone removed $(grep -a '^UPDATE del' "$W/dns.log" | tail -n +1 | grep -c "cone.$Z.*A") times, ctwo removed $(grep -a '^UPDATE del' "$W/dns.log" | grep -c "ctwo.$Z.*A") times; now cone [$(A "cone.$Z")] ctwo [$(A "ctwo.$Z")]"
r=$(grep -a '^UPDATE del' "$W/dns.log" | grep -c -E "(cone|ctwo).$Z.*A")
[ "$r" = 0 ] && verdict ok "1c neither clone removed the other's record" || verdict bad "1c a clone removes the other's record as an orphan ($r removals)"
grep -a 'controller:records' "$W/srv.out" | grep -a -E 'cone|ctwo' | tail -4 | cut -c1-190
kill "$S1" "$S2" 2>/dev/null; SPID=""
echo
[ "$DEF" = 0 ] && echo "HELD" || echo "DEFEATED ($DEF)"
