package main

import (
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/mlkem"
	"crypto/rand"
	"crypto/sha512"
	"net"
	"os"
	"testing"
)

// go test -bench . -benchtime 2000x : cost of each primitive in the exchange.
func BenchmarkMLKEM1024KeyGen(b *testing.B) {
	for b.Loop() {
		mlkem.GenerateKey1024()
	}
}
func BenchmarkMLKEM1024Encaps(b *testing.B) {
	dk, _ := mlkem.GenerateKey1024()
	ek := dk.EncapsulationKey()
	for b.Loop() {
		ek.Encapsulate()
	}
}
func BenchmarkMLKEM1024ParseEK(b *testing.B) {
	dk, _ := mlkem.GenerateKey1024()
	eb := dk.EncapsulationKey().Bytes()
	for b.Loop() {
		mlkem.NewEncapsulationKey1024(eb)
	}
}
func BenchmarkMLKEM1024Decaps(b *testing.B) {
	dk, _ := mlkem.GenerateKey1024()
	_, ct := dk.EncapsulationKey().Encapsulate()
	for b.Loop() {
		dk.Decapsulate(ct)
	}
}
func BenchmarkP384KeyGen(b *testing.B) {
	for b.Loop() {
		ecdh.P384().GenerateKey(rand.Reader)
	}
}
func BenchmarkP384ECDH(b *testing.B) {
	a, _ := ecdh.P384().GenerateKey(rand.Reader)
	c, _ := ecdh.P384().GenerateKey(rand.Reader)
	for b.Loop() {
		a.ECDH(c.PublicKey())
	}
}
func BenchmarkHKDFSHA384(b *testing.B) {
	ikm := make([]byte, 48*3+64)
	salt := make([]byte, 48)
	for b.Loop() {
		hkdf.Key(sha512.New384, ikm, salt, "x", 32)
	}
}

// Whole exchange in memory (both roles, no network, no install).
func benchExchange(b *testing.B, pfs bool) {
	mk := func(n string) (Static, Pub) {
		dk, _ := mlkem.GenerateKey1024()
		sp, _ := ecdh.P384().GenerateKey(rand.Reader)
		wg := make([]byte, 32)
		rand.Read(wg)
		var k [32]byte
		copy(k[:], wg)
		return Static{Node: n, Seed: dk.Bytes(), P384: sp.Bytes()}, Pub{Node: n, WG: keyString(k), EK: dk.EncapsulationKey().Bytes(), P384: sp.PublicKey().Bytes()}
	}
	sa, pa := mk("a")
	sb, pb := mk("b")
	mkKeys := func(s Static) *keys {
		k := &keys{self: s, pubs: map[string]Pub{"a": pa, "b": pb}, byWG: map[string]Pub{pa.WG: pa, pb.WG: pb}}
		k.dk, _ = mlkem.NewDecapsulationKey1024(s.Seed)
		k.sp, _ = ecdh.P384().NewPrivateKey(s.P384)
		k.myPub = k.pubs[s.Node]
		return k
	}
	ka, kb := mkKeys(sa), mkKeys(sb)
	for b.Loop() {
		c1, c2 := net.Pipe()
		done := make(chan error, 1)
		go func() { _, err := kb.respond(c2); done <- err }()
		if _, err := ka.initiate(c1, pb, 1, pfs, nil); err != nil {
			b.Fatal(err)
		}
		if err := <-done; err != nil {
			b.Fatal(err)
		}
		c1.Close()
		c2.Close()
	}
}
func BenchmarkExchangeStatic(b *testing.B)    { benchExchange(b, false) }
func BenchmarkExchangeStaticPFS(b *testing.B) { benchExchange(b, true) }

var _ = os.Getenv
