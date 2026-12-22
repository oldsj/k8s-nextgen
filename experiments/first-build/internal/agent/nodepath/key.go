package nodepath

// The node's WireGuard key: made on the node, kept in a file of mode 0600 beside the node key,
// and given to the kernel by `wg set ... private-key FILE`, so that it is never printed, never on
// a command line and never in a process's environment. Only its public half leaves the node.

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// KeyFile is the key's file in the agent's state directory, beside the node key ("key").
const KeyFile = "path.key"

// KeyPath is the key file in dir.
func KeyPath(dir string) string { return filepath.Join(dir, KeyFile) }

// LoadKey reads the key file and returns its public half. It refuses a file that others can
// read or write: the key may have been read, and a new one is made by deleting the file.
func LoadKey(dir string) (pub string, err error) {
	p := KeyPath(dir)
	st, err := os.Stat(p)
	if err != nil {
		return "", err
	}
	if m := st.Mode(); !m.IsRegular() || m.Perm()&0o077 != 0 {
		return "", fmt.Errorf("%s is mode %o, not 0600: the key may have been read; delete the file and a new key is made at the next apply", p, m.Perm())
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return "", err
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(b)))
	if err != nil || len(raw) != 32 {
		return "", fmt.Errorf("%s does not hold a WireGuard key", p)
	}
	k, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil {
		return "", fmt.Errorf("%s: %v", p, err)
	}
	return base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()), nil
}

// EnsureKey loads the key, or makes it when there is none. made says it was made now.
func EnsureKey(dir string) (pub string, made bool, err error) {
	pub, err = LoadKey(dir)
	if err == nil || !errors.Is(err, os.ErrNotExist) {
		return pub, false, err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", false, err
	}
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return "", false, err
	}
	raw := k.Bytes()
	// Clamped as wg genkey clamps; X25519 clamps again on use, so the public half is the same.
	raw[0] &= 248
	raw[31] = raw[31]&127 | 64
	p := KeyPath(dir)
	tmp := p + ".tmp"
	os.Remove(tmp)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return "", false, err
	}
	_, err = f.WriteString(base64.StdEncoding.EncodeToString(raw) + "\n")
	if err2 := f.Sync(); err == nil {
		err = err2
	}
	if err2 := f.Close(); err == nil {
		err = err2
	}
	clear(raw)
	if err == nil {
		err = os.Rename(tmp, p)
	}
	if err != nil {
		os.Remove(tmp)
		return "", false, err
	}
	pub, err = LoadKey(dir)
	return pub, err == nil, err
}
