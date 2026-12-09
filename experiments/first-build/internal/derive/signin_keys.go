package derive

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"slices"
	"strings"
)

// The one rule for a provider's signing key that sign-in at the gateway can use
// (plans/c4-sign-in.md, D5 and D8). The sign-in controller applies it before it records a
// provider's keys, so a provider none of whose keys the gateway would keep fails the
// controller's check (R0604) and not every sign-in. The gateway keeps its own check of what it
// is sent; the limits are these, and it can call SignInKeys for the same answer.
//
// No JOSE library takes part: a key is parsed from its JSON members here, and its use and
// algorithm are checked here.
const (
	SignInRSAMinBits = 2048
	SignInRSAMaxBits = 4096  // the most the gateway's JOSE library takes in a JWK
	SignInKeysMax    = 64    // keys in a provider's set
	SignInJWKSMax    = 65536 // bytes of kept keys, the provider_metadata field's limit
)

// algsOf lists the signing algorithms a key of this type can verify.
func algsOf(kty, crv string) []string {
	switch {
	case kty == "RSA":
		return []string{"RS256", "RS384", "RS512", "PS256", "PS384", "PS512"}
	case kty == "EC" && crv == "P-256":
		return []string{"ES256"}
	case kty == "EC" && crv == "P-384":
		return []string{"ES384"}
	case kty == "EC" && crv == "P-521":
		return []string{"ES512"}
	case kty == "OKP" && crv == "Ed25519":
		return []string{"EdDSA"}
	}
	return nil
}

// SignInKeys keeps the public signing keys of a JWK Set that can verify one of algs, and
// writes them out again as a JWK Set holding only each key's type, identifier, algorithm, use
// and public numbers. dropped says why each other key was left out.
func SignInKeys(body []byte, algs []string) (jwks []byte, dropped []string, err error) {
	var set struct {
		Keys []json.RawMessage `json:"keys"`
	}
	if json.Unmarshal(body, &set) != nil || set.Keys == nil {
		return nil, nil, errors.New("its answer is not a JWK Set")
	}
	if len(set.Keys) > SignInKeysMax {
		return nil, nil, fmt.Errorf("it lists %d keys, over the limit of %d", len(set.Keys), SignInKeysMax)
	}
	b64 := base64.RawURLEncoding
	num := func(s string) ([]byte, bool) {
		b, err := b64.DecodeString(s)
		return b, err == nil && len(b) > 0
	}
	kept := []map[string]string{}
	for i, raw := range set.Keys {
		drop := func(why string) { dropped = append(dropped, fmt.Sprintf("key %d: %s", i+1, why)) }
		var members map[string]json.RawMessage
		if json.Unmarshal(raw, &members) != nil {
			drop("not a JSON object")
			continue
		}
		if slices.ContainsFunc([]string{"d", "p", "q", "dp", "dq", "qi", "oth", "k", "priv"}, func(m string) bool { _, has := members[m]; return has }) {
			drop("it has a private or symmetric member; a provider publishes public keys only")
			continue
		}
		var k struct{ Kty, Use, Alg, Kid, Crv, N, E, X, Y string }
		if json.Unmarshal(raw, &k) != nil {
			drop("a member is not text")
			continue
		}
		can := algsOf(k.Kty, k.Crv)
		switch {
		case can == nil:
			drop("its type is not RSA, P-256, P-384, P-521 or Ed25519")
			continue
		case k.Use != "" && k.Use != "sig":
			drop("it is not for signing")
			continue
		case len(k.Kid) > 255:
			drop("its identifier is over 255 bytes")
			continue
		case k.Alg != "" && (!slices.Contains(can, k.Alg) || !slices.Contains(algs, k.Alg)):
			drop("its algorithm is not one sign-in accepts from this provider")
			continue
		case !slices.ContainsFunc(can, func(a string) bool { return slices.Contains(algs, a) }):
			drop("the provider lists no accepted algorithm for a key of its type")
			continue
		}
		out := map[string]string{"kty": k.Kty, "use": "sig"}
		if k.Kid != "" {
			out["kid"] = k.Kid
		}
		if k.Alg != "" {
			out["alg"] = k.Alg
		}
		switch k.Kty {
		case "RSA":
			n, okN := num(k.N)
			e, okE := num(k.E)
			if !okN || !okE {
				drop("its numbers are not base64url")
				continue
			}
			N, E := new(big.Int).SetBytes(n), new(big.Int).SetBytes(e)
			if N.BitLen() < SignInRSAMinBits || N.BitLen() > SignInRSAMaxBits || N.Bit(0) == 0 {
				drop(fmt.Sprintf("an RSA key of %d bits; %d to %d are accepted", N.BitLen(), SignInRSAMinBits, SignInRSAMaxBits))
				continue
			}
			if !E.IsInt64() || E.Int64() < 3 || E.Int64() > 1<<31-1 || E.Bit(0) == 0 {
				drop("its RSA exponent is not an odd number from 3 to 2^31-1")
				continue
			}
			out["n"], out["e"] = b64.EncodeToString(N.Bytes()), b64.EncodeToString(E.Bytes())
		case "EC":
			curve, size := elliptic.P256(), 32
			switch k.Crv {
			case "P-384":
				curve, size = elliptic.P384(), 48
			case "P-521":
				curve, size = elliptic.P521(), 66
			}
			x, okX := num(k.X)
			y, okY := num(k.Y)
			if !okX || !okY || len(x) != size || len(y) != size {
				drop("its coordinates are not the curve's size")
				continue
			}
			if _, err := ecdsa.ParseUncompressedPublicKey(curve, slices.Concat([]byte{4}, x, y)); err != nil {
				drop("its point is not on the curve")
				continue
			}
			out["crv"], out["x"], out["y"] = k.Crv, b64.EncodeToString(x), b64.EncodeToString(y)
		case "OKP":
			x, ok := num(k.X)
			if !ok || len(x) != 32 {
				drop("an Ed25519 key is 32 bytes")
				continue
			}
			out["crv"], out["x"] = k.Crv, b64.EncodeToString(x)
		}
		kept = append(kept, out)
	}
	if len(kept) == 0 {
		why := "it lists no key"
		if len(dropped) > 0 {
			why = fmt.Sprintf("none of its %d keys can be used: %s", len(set.Keys), strings.Join(dropped[:min(3, len(dropped))], "; "))
		}
		return nil, dropped, errors.New(why)
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(map[string]any{"keys": kept}); err != nil {
		return nil, dropped, err
	}
	jwks = bytes.TrimSpace(buf.Bytes())
	if len(jwks) > SignInJWKSMax {
		return nil, dropped, fmt.Errorf("its public signing keys take %d bytes, over the limit of %d", len(jwks), SignInJWKSMax)
	}
	return jwks, dropped, nil
}
