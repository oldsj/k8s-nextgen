package gateway

// Sealing (plans/c4-sign-in.md, D6). Nothing else is in this file.
//
// A sealed value is `v1.<key id>.<base64url, no padding, of a 12-byte random nonce followed by
// the AES-256-GCM output>`. The plain text is JSON with an expiry, and opening checks the
// expiry, so no sealed value outlives it. Each use has its own key, derived from the gateway
// key with HKDF-SHA-384 and an info string that names the use and, for a route's values, the
// route's identity. Each use also has its own additional data, so a value sealed for one use,
// host or provider opens nowhere else.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha512"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"
)

const (
	sealVersion = "v1"
	sealInfo    = "nextgen sign-in v1 " // then the use, and for a route's values a space and its identity
	// sealMax bounds a sealed value: a cookie must stay under the browsers' 4,096 bytes.
	sealMax = 3800
)

var (
	errSealSize = errors.New("the sealed value is too long")
	sealB64     = base64.RawURLEncoding.Strict()
)

// gatewayKey is one key the control plane sent: 32 bytes and the id sealed values carry.
type gatewayKey struct {
	id  string
	key []byte
}

// expirer is a sealed plain text: every one carries its expiry, in Unix seconds.
type expirer interface{ expiry() int64 }

type sealKey struct {
	id   string
	aead cipher.AEAD
}

// sealer seals and opens the values of one use. It seals with its first key and opens with
// any of them.
type sealer struct {
	use  string
	keys []sealKey
}

// newSealer derives one use's keys. use is "state", "start", "ticket" or "cookie"; scope is
// the route's identity, or "" for the state.
func newSealer(keys []gatewayKey, use, scope string) (*sealer, error) {
	if len(keys) == 0 {
		return nil, errors.New("no key")
	}
	info := sealInfo + use
	if scope != "" {
		info += " " + scope
	}
	s := &sealer{use: use}
	for _, k := range keys {
		if len(k.key) != 32 {
			return nil, errors.New("a gateway key is not 32 bytes")
		}
		dk, err := hkdf.Key(sha512.New384, k.key, nil, info, 32)
		if err != nil {
			return nil, err
		}
		blk, err := aes.NewCipher(dk)
		if err != nil {
			return nil, err
		}
		aead, err := cipher.NewGCM(blk)
		if err != nil {
			return nil, err
		}
		s.keys = append(s.keys, sealKey{id: k.id, aead: aead})
	}
	return s, nil
}

// aad is the additional data: the format's version, the key id, the use and the parts the use
// binds (a host, the issuer, the client ID), as a JSON array, so no two lists of parts read
// the same.
func (s *sealer) aad(kid string, parts []string) []byte {
	b, _ := json.Marshal(append([]string{sealVersion, kid, s.use}, parts...))
	return b
}

// seal returns v's sealed text. It refuses one longer than sealMax.
func (s *sealer) seal(parts []string, v expirer) (string, error) {
	plain, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	k := s.keys[0]
	nonce := make([]byte, 12, 12+len(plain)+16)
	rand.Read(nonce) // never returns an error since Go 1.24
	out := k.aead.Seal(nonce, nonce, plain, s.aad(k.id, parts))
	text := sealVersion + "." + k.id + "." + sealB64.EncodeToString(out)
	if len(text) > sealMax {
		return "", errSealSize
	}
	return text, nil
}

// open reads a sealed text into v. It reports false for a text this sealer did not make, for
// other parts, and for one that has expired: the caller learns nothing more, and neither does
// whoever sent it.
func (s *sealer) open(parts []string, text string, v expirer, now time.Time) bool {
	if len(text) > sealMax {
		return false
	}
	ver, rest, ok := strings.Cut(text, ".")
	if !ok || ver != sealVersion {
		return false
	}
	kid, body, ok := strings.Cut(rest, ".")
	if !ok {
		return false
	}
	// One text per value: Go's decoder skips CR and LF, and unless strict it accepts stray
	// trailing bits, either of which would let one sealed value be written many ways.
	if strings.ContainsAny(body, "\r\n") {
		return false
	}
	raw, err := sealB64.DecodeString(body)
	if err != nil || len(raw) < 12+16 {
		return false
	}
	for _, k := range s.keys {
		if k.id != kid {
			continue
		}
		plain, err := k.aead.Open(nil, raw[:12], raw[12:], s.aad(kid, parts))
		if err != nil {
			return false
		}
		if json.Unmarshal(plain, v) != nil {
			return false
		}
		return now.Unix() < v.expiry()
	}
	return false
}
