package nodeproto

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
)

// The node's key (decision 3 of stage 4): a P-384 key made on the node, which never leaves it.
// The first welcome records the key's fingerprint on node_session. Every hello proves the key
// by signing the nonce from the upgrade, so a proof cannot be replayed on another connection.

// NonceHeader carries the nonce in the upgrade's 101 reply: 32 random bytes, in hex.
const NonceHeader = "Nextgen-Nonce"

// NonceSize is the nonce's length in bytes.
const NonceSize = 32

// proofContext starts every signed message, so a proof means one thing only.
const proofContext = "nextgen node hello proof, protocol 2"

// NewKey makes a node key.
func NewKey() (*ecdsa.PrivateKey, error) { return ecdsa.GenerateKey(elliptic.P384(), rand.Reader) }

// EncodeKey is a public key on the wire: base64 of its PKIX DER encoding.
func EncodeKey(pub *ecdsa.PublicKey) (string, error) {
	der, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(der), nil
}

// ParseKey reads a key from the wire. Only P-384 is accepted.
func ParseKey(s string) (*ecdsa.PublicKey, error) {
	der, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return nil, fmt.Errorf("the key is not base64: %v", err)
	}
	k, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return nil, fmt.Errorf("the key is not a PKIX public key: %v", err)
	}
	pub, ok := k.(*ecdsa.PublicKey)
	if !ok || pub.Curve != elliptic.P384() {
		return nil, errors.New("the key is not a P-384 ECDSA key")
	}
	return pub, nil
}

// Fingerprint names a wire key: "sha256:" and the hex SHA-256 of its DER encoding. It is what
// node_session records. A key that is not base64 is named by its text.
func Fingerprint(key string) string {
	der, err := base64.StdEncoding.DecodeString(key)
	if err != nil {
		der = []byte(key)
	}
	s := sha256.Sum256(der)
	return "sha256:" + hex.EncodeToString(s[:])
}

// MarshalPrivate is the key file's content: PEM of PKCS #8. The file is written mode 0600.
func MarshalPrivate(k *ecdsa.PrivateKey) ([]byte, error) {
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		return nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), nil
}

// ParsePrivate reads a key file written by MarshalPrivate.
func ParsePrivate(b []byte) (*ecdsa.PrivateKey, error) {
	blk, _ := pem.Decode(b)
	if blk == nil || blk.Type != "PRIVATE KEY" {
		return nil, errors.New("the key file holds no PEM private key")
	}
	k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
	if err != nil {
		return nil, err
	}
	ek, ok := k.(*ecdsa.PrivateKey)
	if !ok || ek.Curve != elliptic.P384() {
		return nil, errors.New("the key file holds no P-384 ECDSA key")
	}
	return ek, nil
}

// ProofMessage is what a hello's proof signs: the context string, the nonce, and the hello's
// node, incarnation, run and key, each with its length.
func ProofMessage(nonce []byte, h *Hello) []byte {
	var b []byte
	put := func(p []byte) {
		b = binary.BigEndian.AppendUint32(b, uint32(len(p)))
		b = append(b, p...)
	}
	put([]byte(proofContext))
	put(nonce)
	put([]byte(h.Node))
	put(h.Incarnation[:])
	put(h.Run[:])
	put([]byte(h.Key))
	return b
}

// Prove sets h.Key and h.Proof for this connection's nonce.
func Prove(k *ecdsa.PrivateKey, nonce []byte, h *Hello) error {
	key, err := EncodeKey(&k.PublicKey)
	if err != nil {
		return err
	}
	h.Key = key
	d := sha512.Sum384(ProofMessage(nonce, h))
	sig, err := ecdsa.SignASN1(rand.Reader, k, d[:])
	if err != nil {
		return err
	}
	h.Proof = base64.StdEncoding.EncodeToString(sig)
	return nil
}

// VerifyProof checks h.Proof against h.Key and the connection's nonce.
func VerifyProof(nonce []byte, h *Hello) error {
	if h.Key == "" || h.Proof == "" {
		return errors.New("the hello carries no key or no proof")
	}
	pub, err := ParseKey(h.Key)
	if err != nil {
		return err
	}
	sig, err := base64.StdEncoding.DecodeString(h.Proof)
	if err != nil {
		return fmt.Errorf("the proof is not base64: %v", err)
	}
	d := sha512.Sum384(ProofMessage(nonce, h))
	if !ecdsa.VerifyASN1(pub, d[:], sig) {
		return errors.New("the proof does not verify against the key and this connection's nonce")
	}
	return nil
}

func newNonce() []byte {
	b := make([]byte, NonceSize)
	rand.Read(b)
	return b
}
