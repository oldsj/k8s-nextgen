// Command standin stands between `nextgen` and `ngd` for scripts/cli.sh. It passes every
// request on as it came, but for what no `ngd` does on demand:
//
//   - it answers GET /v1/outcomes, since what ngd says there takes a node. What becomes of an
//     object goes by its name: `fails` fails, `stuck` has a diagnosis that waiting does not mend, `mends`
//     has one that does, `slow` is never decided, and any other converges at the second question;
//   - it passes on the first apply that holds an object named `cut`, and closes the connection
//     in place of the answer;
//   - it writes a line of the control plane's on a plan's reference to `elsewhere`.
//
// It has an authority of its own, so its pin is not ngd's. It prints "ADDRESS PIN" and serves
// until it is stopped.
//
//	standin NGD_ADDRESS NGD_PIN
package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"
)

const serverName = "control-plane.nextgen.invalid"

func must[T any](v T, err error) T {
	if err != nil {
		log.Fatal("standin: ", err)
	}
	return v
}

func pinOf(spki []byte) string { return fmt.Sprintf("sha384:%x", sha512.Sum384(spki)) }

func identity() (tls.Certificate, string) {
	signer := must(ecdsa.GenerateKey(elliptic.P384(), rand.Reader))
	key := must(ecdsa.GenerateKey(elliptic.P384(), rand.Reader))
	from, to := time.Now().Add(-time.Hour), time.Now().Add(time.Hour)
	authority := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: from, NotAfter: to, IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), NotBefore: from, NotAfter: to, DNSNames: []string{serverName},
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	root := must(x509.CreateCertificate(rand.Reader, authority, authority, &signer.PublicKey, signer))
	cert := must(x509.CreateCertificate(rand.Reader, leaf, authority, &key.PublicKey, signer))
	return tls.Certificate{Certificate: [][]byte{cert, root}, PrivateKey: key}, pinOf(must(x509.MarshalPKIXPublicKey(&signer.PublicKey)))
}

type written struct {
	Kind string `json:"kind"`
	Name string `json:"name"`
	ID   string `json:"id"`
	Rev  any    `json:"rev"`
}

type standin struct {
	ngd    string
	client http.Client

	mu    sync.Mutex
	cut   bool
	made  map[string][]written
	index map[string]any
	asked map[string]int
}

func (s *standin) outcomes(w http.ResponseWriter, changeset string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.asked[changeset]++
	n := s.asked[changeset]
	out := []map[string]any{}
	for _, o := range s.made[changeset] {
		state, why, code := "progressing", "waits for its instance", ""
		switch {
		case o.Name == "slow":
		case o.Name == "fails":
			state, why = "failed", "its image does not exist"
		case o.Name == "stuck":
			why, code = "the image cannot be read", "R0101"
		case o.Name == "mends" && n < 3:
			why, code = "it exited on start", "R0102"
		case n > 1:
			state, why = "converged", "one instance is ready"
		}
		one := map[string]any{"kind": o.Kind, "name": o.Name, "id": o.ID, "rev": o.Rev, "state": state, "why": why}
		if code != "" {
			one["diagnosis"] = code
		}
		out = append(out, one)
	}
	json.NewEncoder(w).Encode(map[string]any{"changeset": changeset, "index": s.index[changeset], "outcomes": out})
}

func (s *standin) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/v1/outcomes" {
		s.outcomes(w, r.URL.Query().Get("changeset"))
		return
	}
	body, _ := io.ReadAll(r.Body)
	ask := must(http.NewRequest(r.Method, "https://"+s.ngd+r.URL.RequestURI(), bytes.NewReader(body)))
	ask.Header = r.Header
	reply, err := s.client.Do(ask)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	defer reply.Body.Close()
	answer, _ := io.ReadAll(reply.Body)
	if reply.StatusCode == http.StatusOK && r.URL.Path == "/v1/apply" {
		var applied struct {
			Changeset string    `json:"changeset"`
			Index     any       `json:"index"`
			Objects   []written `json:"objects"`
		}
		json.Unmarshal(answer, &applied)
		s.mu.Lock()
		s.made[applied.Changeset], s.index[applied.Changeset] = applied.Objects, applied.Index
		drop := !s.cut && len(applied.Objects) == 1 && applied.Objects[0].Name == "cut"
		s.cut = s.cut || drop
		s.mu.Unlock()
		if drop {
			panic(http.ErrAbortHandler)
		}
	}
	if reply.StatusCode == http.StatusOK && r.URL.Path == "/v1/plan" {
		var plan map[string]any
		json.Unmarshal(answer, &plan)
		refs, _ := plan["references"].([]any)
		for _, ref := range refs {
			if m, ok := ref.(map[string]any); ok && m["target"] == "elsewhere" {
				m["message"] = "the control plane's own words"
				answer, _ = json.Marshal(plan)
			}
		}
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(answer)))
	w.WriteHeader(reply.StatusCode)
	w.Write(answer)
}

func main() {
	if len(os.Args) != 3 {
		log.Fatal("usage: standin NGD_ADDRESS NGD_PIN")
	}
	cert, pin := identity()
	want := os.Args[2]
	upstream := &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{0x11ed}, ServerName: serverName,
		InsecureSkipVerify: true, // the pin decides, below
		VerifyConnection: func(cs tls.ConnectionState) error {
			if n := len(cs.PeerCertificates); n != 2 || pinOf(cs.PeerCertificates[1].RawSubjectPublicKeyInfo) != want {
				return errors.New("this is not the ngd it was given")
			}
			return nil
		}}
	s := &standin{ngd: os.Args[1], client: http.Client{Transport: &http.Transport{TLSClientConfig: upstream}},
		made: map[string][]written{}, index: map[string]any{}, asked: map[string]int{}}
	l := must(tls.Listen("tcp", "127.0.0.1:0", &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{0x11ed},
		Certificates: []tls.Certificate{cert}, NextProtos: []string{"http/1.1"}}))
	fmt.Println(l.Addr(), pin)
	log.Fatal((&http.Server{Handler: s, ErrorLog: log.New(io.Discard, "", 0)}).Serve(l))
}
