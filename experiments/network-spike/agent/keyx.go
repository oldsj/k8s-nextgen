package main

// keyx: the hybrid P-384 + ML-KEM-1024 exchange of ADR 0024, run over the underlay and
// authenticated by each node's published static keys. Its output becomes the WireGuard
// preshared key for the pair.
//
//   msg1 I->R: ver | flags | counter(8) | wgI(32) | eI (P-384, 97) | ctR = Encaps(ekR) (1568) [| ekE (1568) if PFS]
//   msg2 R->I: eR (97) | ctI = Encaps(ekI) (1568) [| ctE = Encaps(ekE) (1568)] | tagR (48)
//   msg3 I->R: tagI (48)
//
//   ikm  = ECDH(eI,eR) || ECDH(eI,sR) || ECDH(sI,eR) || ssR || ssI [|| ssE]
//   T    = SHA-384(label || pubs(I) || pubs(R) || msg1 || msg2 without tag)
//   prk  = HKDF-Extract(SHA-384, ikm, salt=T)
//   psk  = HKDF-Expand(prk, "mesh-psk v1 psk", 32);  kc = HKDF-Expand(prk, "mesh-psk v1 confirm", 48)
//   tagR = HMAC-SHA384(kc, "R"||T), tagI = HMAC-SHA384(kc, "I"||T)

import (
	"bytes"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/mlkem"
	"crypto/rand"
	"crypto/sha512"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"sort"
	"strings"
	"sync/atomic"
	"time"

	"golang.zx2c4.com/wireguard/wgctrl"
	"golang.zx2c4.com/wireguard/wgctrl/wgtypes"
)

const label = "mesh-psk v1"

type Static struct {
	Node string `json:"node"`
	Seed []byte `json:"mlkem_seed"`
	P384 []byte `json:"p384_priv"`
}

// Pub is what the control plane publishes per node (state per node, not per pair).
type Pub struct {
	Node string `json:"node"`
	WG   string `json:"wg"`
	EK   []byte `json:"mlkem1024_ek"`
	P384 []byte `json:"p384_pub"`
	Addr string `json:"underlay"`
}

type keys struct {
	self  Static
	dk    *mlkem.DecapsulationKey1024
	sp    *ecdh.PrivateKey
	pubs  map[string]Pub // by node
	byWG  map[string]Pub
	myPub Pub
}

func loadKeys(staticPath, pubsPath string) *keys {
	var s Static
	must(readJSON(staticPath, &s))
	k := &keys{self: s, pubs: map[string]Pub{}, byWG: map[string]Pub{}}
	var err error
	k.dk, err = mlkem.NewDecapsulationKey1024(s.Seed)
	must(err)
	k.sp, err = ecdh.P384().NewPrivateKey(s.P384)
	must(err)
	var list []Pub
	must(readJSON(pubsPath, &list))
	for _, p := range list {
		k.pubs[p.Node] = p
		k.byWG[p.WG] = p
	}
	k.myPub = k.pubs[s.Node]
	return k
}

func readJSON(p string, v any) error {
	b, err := os.ReadFile(p)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

func must(err error) {
	if err != nil {
		log.Fatal(err)
	}
}

func cmdKeygen(args []string) {
	fs := flag.NewFlagSet("keygen", flag.ExitOnError)
	node := fs.String("node", "", "node name")
	wg := fs.String("wgpub", "", "WireGuard public key")
	addr := fs.String("addr", "", "underlay address")
	out := fs.String("out", "/tmp/keys/static.json", "")
	fs.Parse(args)
	dk, err := mlkem.GenerateKey1024()
	must(err)
	sp, err := ecdh.P384().GenerateKey(rand.Reader)
	must(err)
	os.MkdirAll("/tmp/keys", 0700)
	b, _ := json.Marshal(Static{Node: *node, Seed: dk.Bytes(), P384: sp.Bytes()})
	must(os.WriteFile(*out, b, 0600))
	p, _ := json.Marshal(Pub{Node: *node, WG: *wg, EK: dk.EncapsulationKey().Bytes(), P384: sp.PublicKey().Bytes(), Addr: *addr})
	fmt.Println(string(p))
}

// ---- wire helpers

func writeMsg(w io.Writer, b []byte) error {
	var h [4]byte
	binary.BigEndian.PutUint32(h[:], uint32(len(b)))
	if _, err := w.Write(append(h[:], b...)); err != nil {
		return err
	}
	return nil
}

func readMsg(r io.Reader) ([]byte, error) {
	var h [4]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(h[:])
	if n > 1<<16 {
		return nil, errors.New("message too long")
	}
	b := make([]byte, n)
	_, err := io.ReadFull(r, b)
	return b, err
}

func pubBytes(p Pub) []byte {
	wg, _ := wgtypes.ParseKey(p.WG)
	var b []byte
	b = append(b, wg[:]...)
	b = append(b, p.EK...)
	b = append(b, p.P384...)
	return b
}

func transcript(pI, pR Pub, m1, m2body []byte) []byte {
	h := sha512.New384()
	h.Write([]byte(label))
	h.Write(pubBytes(pI))
	h.Write(pubBytes(pR))
	h.Write(m1)
	h.Write(m2body)
	return h.Sum(nil)
}

func derive(ikm, T []byte) (psk, kc []byte) {
	prk, err := hkdf.Extract(sha512.New384, ikm, T)
	must(err)
	psk, err = hkdf.Expand(sha512.New384, prk, label+" psk", 32)
	must(err)
	kc, err = hkdf.Expand(sha512.New384, prk, label+" confirm", 48)
	must(err)
	return
}

func tag(kc []byte, role string, T []byte) []byte {
	m := hmac.New(sha512.New384, kc)
	m.Write([]byte(role))
	m.Write(T)
	return m.Sum(nil)
}

const (
	p384Len = 97
	ctLen   = 1568
	ekLen   = 1568
	tagLen  = 48
	flagPFS = 1
)

type result struct {
	PSK                [32]byte
	Peer               Pub
	Counter            uint64
	TxBytes, RxBytes   int
	Total, Compute     time.Duration
}

// initiate runs one exchange as initiator over conn.
func (k *keys) initiate(conn net.Conn, peer Pub, counter uint64, pfs bool, beforeConfirm func([32]byte)) (*result, error) {
	t0 := time.Now()
	var compute time.Duration
	c0 := time.Now()
	ekR, err := mlkem.NewEncapsulationKey1024(peer.EK)
	if err != nil {
		return nil, err
	}
	sR, err := ecdh.P384().NewPublicKey(peer.P384)
	if err != nil {
		return nil, err
	}
	eI, _ := ecdh.P384().GenerateKey(rand.Reader)
	ssR, ctR := ekR.Encapsulate()
	var dkE *mlkem.DecapsulationKey1024
	wgI, _ := wgtypes.ParseKey(k.myPub.WG)
	m1 := []byte{1, 0}
	if pfs {
		m1[1] = flagPFS
	}
	m1 = binary.BigEndian.AppendUint64(m1, counter)
	m1 = append(m1, wgI[:]...)
	m1 = append(m1, eI.PublicKey().Bytes()...)
	m1 = append(m1, ctR...)
	if pfs {
		dkE, _ = mlkem.GenerateKey1024()
		m1 = append(m1, dkE.EncapsulationKey().Bytes()...)
	}
	compute += time.Since(c0)
	if err := writeMsg(conn, m1); err != nil {
		return nil, err
	}
	m2, err := readMsg(conn)
	if err != nil {
		return nil, err
	}
	c0 = time.Now()
	want := p384Len + ctLen + tagLen
	if pfs {
		want += ctLen
	}
	if len(m2) != want {
		return nil, fmt.Errorf("msg2 length %d, want %d", len(m2), want)
	}
	body, tagR := m2[:len(m2)-tagLen], m2[len(m2)-tagLen:]
	eR, err := ecdh.P384().NewPublicKey(body[:p384Len])
	if err != nil {
		return nil, err
	}
	ssI, err := k.dk.Decapsulate(body[p384Len : p384Len+ctLen])
	if err != nil {
		return nil, err
	}
	ee, err := eI.ECDH(eR)
	if err != nil {
		return nil, err
	}
	es, err := eI.ECDH(sR) // proves R holds its static P-384 key
	if err != nil {
		return nil, err
	}
	se, err := k.sp.ECDH(eR) // proves I holds its static P-384 key
	if err != nil {
		return nil, err
	}
	ikm := concat(ee, es, se, ssR, ssI)
	if pfs {
		ssE, err := dkE.Decapsulate(body[p384Len+ctLen : p384Len+2*ctLen])
		if err != nil {
			return nil, err
		}
		ikm = append(ikm, ssE...)
	}
	T := transcript(k.myPub, peer, m1, body)
	psk, kc := derive(ikm, T)
	if !hmac.Equal(tagR, tag(kc, "R", T)) {
		return nil, errors.New("responder confirmation failed")
	}
	m3 := tag(kc, "I", T)
	compute += time.Since(c0)
	if beforeConfirm != nil {
		// The initiator installs before it confirms, so when the responder installs on the
		// confirmation, both sides hold the key.
		var k32 [32]byte
		copy(k32[:], psk)
		beforeConfirm(k32)
	}
	if err := writeMsg(conn, m3); err != nil {
		return nil, err
	}
	r := &result{Peer: peer, Counter: counter, Total: time.Since(t0), Compute: compute,
		TxBytes: len(m1) + len(m3) + 8, RxBytes: len(m2) + 4}
	copy(r.PSK[:], psk)
	return r, nil
}

// respond runs one exchange as responder over conn.
func (k *keys) respond(conn net.Conn) (*result, error) {
	t0 := time.Now()
	m1, err := readMsg(conn)
	if err != nil {
		return nil, err
	}
	c0 := time.Now()
	if len(m1) < 2+8+32+p384Len+ctLen || m1[0] != 1 {
		return nil, errors.New("bad msg1")
	}
	pfs := m1[1]&flagPFS != 0
	if pfs && len(m1) != 2+8+32+p384Len+ctLen+ekLen || !pfs && len(m1) != 2+8+32+p384Len+ctLen {
		return nil, errors.New("bad msg1 length")
	}
	counter := binary.BigEndian.Uint64(m1[2:10])
	wgI := wgtypes.Key(m1[10:42])
	peer, ok := k.byWG[wgI.String()]
	if !ok {
		return nil, errors.New("unknown initiator") // not published by the control plane
	}
	off := 42
	eI, err := ecdh.P384().NewPublicKey(m1[off : off+p384Len])
	if err != nil {
		return nil, err
	}
	off += p384Len
	ssR, err := k.dk.Decapsulate(m1[off : off+ctLen])
	if err != nil {
		return nil, err
	}
	off += ctLen
	ekI, err := mlkem.NewEncapsulationKey1024(peer.EK)
	if err != nil {
		return nil, err
	}
	sI, err := ecdh.P384().NewPublicKey(peer.P384)
	if err != nil {
		return nil, err
	}
	eR, _ := ecdh.P384().GenerateKey(rand.Reader)
	ssI, ctI := ekI.Encapsulate()
	ee, _ := eR.ECDH(eI)
	es, _ := k.sp.ECDH(eI)
	se, err := eR.ECDH(sI)
	if err != nil {
		return nil, err
	}
	ikm := concat(ee, es, se, ssR, ssI)
	body := concat(eR.PublicKey().Bytes(), ctI)
	if pfs {
		ekE, err := mlkem.NewEncapsulationKey1024(m1[off : off+ekLen])
		if err != nil {
			return nil, err
		}
		ssE, ctE := ekE.Encapsulate()
		ikm = append(ikm, ssE...)
		body = append(body, ctE...)
	}
	T := transcript(peer, k.myPub, m1, body)
	psk, kc := derive(ikm, T)
	m2 := concat(body, tag(kc, "R", T))
	compute := time.Since(c0)
	if err := writeMsg(conn, m2); err != nil {
		return nil, err
	}
	m3, err := readMsg(conn)
	if err != nil {
		return nil, err
	}
	if !hmac.Equal(m3, tag(kc, "I", T)) {
		return nil, errors.New("initiator confirmation failed")
	}
	r := &result{Peer: peer, Counter: counter, Total: time.Since(t0), Compute: compute,
		TxBytes: len(m2) + 4, RxBytes: len(m1) + len(m3) + 8}
	copy(r.PSK[:], psk)
	return r, nil
}

func concat(bs ...[]byte) []byte {
	var out []byte
	for _, b := range bs {
		out = append(out, b...)
	}
	return out
}

// ---- WireGuard installation

type installOpts struct {
	dev     string
	delay   time.Duration
	never   bool
	kick    string // "", "readd"
	verbose bool
}

func lastHS(c *wgctrl.Client, dev string, peer wgtypes.Key) (time.Time, *wgtypes.Peer) {
	d, err := c.Device(dev)
	if err != nil {
		return time.Time{}, nil
	}
	for i := range d.Peers {
		if d.Peers[i].PublicKey == peer {
			return d.Peers[i].LastHandshakeTime, &d.Peers[i]
		}
	}
	return time.Time{}, nil
}

func install(o installOpts, peerWG string, psk [32]byte, counter uint64) {
	if o.never {
		log.Printf("install skipped (never) counter=%d", counter)
		return
	}
	if o.delay > 0 {
		time.Sleep(o.delay)
	}
	c, err := wgctrl.New()
	must(err)
	defer c.Close()
	pk, _ := wgtypes.ParseKey(peerWG)
	key := wgtypes.Key(psk)
	hs0, p := lastHS(c, o.dev, pk)
	t := time.Now()
	if o.kick == "readd" && p != nil {
		// Remove and re-add the peer: drops its sessions so the next packet starts a handshake
		// that already uses the new key.
		ep := p.Endpoint
		aips := p.AllowedIPs
		err = c.ConfigureDevice(o.dev, wgtypes.Config{Peers: []wgtypes.PeerConfig{
			{PublicKey: pk, Remove: true},
			{PublicKey: pk, PresharedKey: &key, Endpoint: ep, ReplaceAllowedIPs: true, AllowedIPs: aips},
		}})
	} else {
		err = c.ConfigureDevice(o.dev, wgtypes.Config{Peers: []wgtypes.PeerConfig{
			{PublicKey: pk, UpdateOnly: true, PresharedKey: &key}}})
	}
	must(err)
	if quietInstall {
		return
	}
	log.Printf("installed counter=%d psk=%x.. at=%s took=%s kick=%q lastHandshake=%s ago",
		counter, psk[:4], t.Format("15:04:05.000"), time.Since(t), o.kick, time.Since(hs0).Round(time.Millisecond))
}

// ---- commands

func cmdKeyx(args []string) {
	if len(args) == 0 {
		log.Fatal("keyx serve|run")
	}
	fs := flag.NewFlagSet("keyx", flag.ExitOnError)
	static := fs.String("static", "/tmp/keys/static.json", "")
	pubs := fs.String("pubs", "/tmp/peers.json", "published keys (stand-in for the control plane)")
	port := fs.Int("port", 7000, "")
	peerName := fs.String("peer", "", "peer node (run)")
	n := fs.Int("n", 1, "exchanges (run)")
	every := fs.Duration("every", 0, "pause between exchanges (run)")
	pfs := fs.Bool("pfs", false, "add an ephemeral ML-KEM-1024 key (run)")
	dev := fs.String("dev", "wg0", "")
	noInstall := fs.Bool("noinstall", false, "never install")
	delay := fs.Duration("delay", 0, "install this much later")
	kick := fs.String("kick", "", "after install: readd")
	via := fs.String("via", "underlay", "underlay or tunnel address of the peer")
	tunnelAddr := fs.String("tunnel", "", "peer's tunnel address when -via tunnel")
	quiet := fs.Bool("q", false, "no per-exchange lines")
	ack := fs.Bool("ack", false, "serve: install, then send an installed message (msg4)")
	fs.Parse(args[1:])
	quietInstall = *quiet
	k := loadKeys(*static, *pubs)
	o := installOpts{dev: *dev, delay: *delay, never: *noInstall, kick: *kick}
	switch args[0] {
	case "serve":
		ln, err := net.Listen("tcp", fmt.Sprintf(":%d", *port))
		must(err)
		log.Printf("keyx responder %s on :%d install=%v delay=%s kick=%q", k.self.Node, *port, !o.never, o.delay, o.kick)
		var inflight atomic.Int32
		for {
			conn, err := ln.Accept()
			if err != nil {
				continue
			}
			go func() {
				defer conn.Close()
				conn.SetDeadline(time.Now().Add(10 * time.Second))
				inflight.Add(1)
				defer inflight.Add(-1)
				r, err := k.respond(conn)
				if err != nil {
					log.Printf("exchange from %s failed: %v", conn.RemoteAddr(), err)
					return
				}
				if !*quiet {
					log.Printf("responded to %s counter=%d compute=%s psk=%x..", r.Peer.Node, r.Counter, r.Compute, r.PSK[:4])
				}
				if *ack {
					// Install (after any delay), then tell the initiator: both sides now hold the key.
					conn.SetDeadline(time.Now().Add(o.delay + 10*time.Second))
					install(o, r.Peer.WG, r.PSK, r.Counter)
					writeMsg(conn, []byte{1})
					return
				}
				go install(o, r.Peer.WG, r.PSK, r.Counter)
			}()
		}
	case "run":
		peer, ok := k.pubs[*peerName]
		if !ok {
			log.Fatalf("peer %s not published", *peerName)
		}
		addr := net.JoinHostPort(peer.Addr, fmt.Sprint(*port))
		if *via == "tunnel" {
			addr = net.JoinHostPort(*tunnelAddr, fmt.Sprint(*port))
		}
		var totals, computes []time.Duration
		var tx, rx int
		for i := 0; i < *n; i++ {
			conn, err := net.DialTimeout("tcp", addr, 5*time.Second)
			if err != nil {
				log.Printf("dial: %v", err)
				time.Sleep(*every)
				continue
			}
			t0 := time.Now()
			counter := uint64(time.Now().UnixNano())
			var before func([32]byte)
			if !*noInstall {
				ik := *kick
				if ik == "ackreadd" {
					ik = ""
				}
				before = func(psk [32]byte) { install(installOpts{dev: *dev, kick: ik}, peer.WG, psk, counter) }
			}
			r, err := k.initiate(conn, peer, counter, *pfs, before)
			if err == nil && *kick == "ackreadd" {
				// Wait for the responder's "installed", then re-add the peer here: the next packet
				// starts a handshake that both sides can complete under the new key.
				conn.SetDeadline(time.Now().Add(2 * time.Minute))
				if _, aerr := readMsg(conn); aerr != nil {
					log.Printf("no installed message: %v", aerr)
				} else {
					c, _ := wgctrl.New()
					pk, _ := wgtypes.ParseKey(peer.WG)
					_, p := lastHS(c, *dev, pk)
					psk := wgtypes.Key(r.PSK)
					c.ConfigureDevice(*dev, wgtypes.Config{Peers: []wgtypes.PeerConfig{
						{PublicKey: pk, Remove: true},
						{PublicKey: pk, PresharedKey: &psk, Endpoint: p.Endpoint, ReplaceAllowedIPs: true, AllowedIPs: p.AllowedIPs}}})
					c.Close()
				}
			}
			conn.Close()
			if err != nil {
				log.Printf("exchange failed: %v", err)
				time.Sleep(*every)
				continue
			}
			tot := time.Since(t0)
			totals = append(totals, tot)
			computes = append(computes, r.Compute)
			tx, rx = r.TxBytes, r.RxBytes
			if !*quiet {
				log.Printf("exchange %d with %s total=%s compute=%s psk=%x..", i, peer.Node, tot, r.Compute, r.PSK[:4])
			}
			if *every > 0 && i < *n-1 {
				time.Sleep(*every)
			}
		}
		fmt.Printf("exchanges=%d pfs=%v bytes_sent=%d bytes_received=%d (framing incl., TCP/IP headers excl.)\n", len(totals), *pfs, tx, rx)
		fmt.Printf("total  p50=%s p99=%s max=%s\n", pct(totals, 50), pct(totals, 99), pct(totals, 100))
		fmt.Printf("initiator compute p50=%s p99=%s\n", pct(computes, 50), pct(computes, 99))
	default:
		log.Fatal("keyx serve|run")
	}
}

func pct(d []time.Duration, p int) time.Duration {
	if len(d) == 0 {
		return 0
	}
	s := append([]time.Duration(nil), d...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	i := (len(s)*p + 99) / 100
	if i < 1 {
		i = 1
	}
	if i > len(s) {
		i = len(s)
	}
	return s[i-1].Round(time.Microsecond)
}

var _ = bytes.Equal
var _ = strings.Join

func keyString(k [32]byte) string { return wgtypes.Key(k).String() }

var quietInstall bool
