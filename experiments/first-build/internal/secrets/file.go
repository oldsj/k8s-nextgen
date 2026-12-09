// Package secrets is the default secret provider and the paths that use it (plans/home-trial.md,
// slice 4; design.md "Secrets"). The store records that a secret exists, its versions and who
// set them; the values live here, encrypted, and never in the store, the log or a message.
//
// This is the smallest version of the design's provider. The root key is a root-only file
// beside the store, not sealed to the machine; there are no recovery shares, no rotation of
// the root key and no delivery to workloads.
package secrets

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

const (
	// FileName is the provider's file in the store's directory.
	FileName = "secrets.sealed"
	// KeyName is the root key's default file, in the store's directory.
	KeyName = "secrets.key"
	// MaxValue is the largest value one version holds.
	MaxValue = 64 << 10

	format   = 1
	keyBytes = 32 // AES-256
	checkAAD = "nextgen secrets key check"
	checkPT  = "nextgen secrets"
)

// File is the default provider: every version's value sealed with AES-256-GCM under one root
// key, in one JSON file that is rewritten whole, synced, and renamed into place on each write.
//
// Each value is sealed with a fresh random 96-bit nonce from crypto/rand, stored before the
// ciphertext. The additional data is the version's address (tenant identity, name, version),
// so a sealed value moved to another address does not open. Random nonces under one key are
// safe to about 2^32 seals, far above what a cluster writes.
type File struct {
	mu   sync.Mutex
	path string
	aead cipher.AEAD
	data fileData
}

type fileData struct {
	Format int               `json:"format"`
	Check  string            `json:"check"`  // checkPT sealed under the key: a wrong key is found at start
	Values map[string]string `json:"values"` // address -> base64(nonce | ciphertext)
}

// Open opens the provider in dir with the root key at keyPath. On a first start, when
// neither file exists, it makes a new key (mode 0600) and an empty provider file. Every other
// mismatch is refused with one line, and nothing is changed:
//   - the key file is missing but the provider file exists;
//   - the provider file is missing but the key file exists;
//   - the key file is readable by group or others, or is not 64 hex digits;
//   - the key does not open the provider file (a wrong key).
func Open(dir, keyPath string) (*File, error) {
	path := filepath.Join(dir, FileName)
	_, ferr := os.Stat(path)
	_, kerr := os.Stat(keyPath)
	switch {
	case os.IsNotExist(ferr) && os.IsNotExist(kerr):
		return create(path, keyPath)
	case ferr != nil && !os.IsNotExist(ferr):
		return nil, fmt.Errorf("secrets: %v", ferr)
	case kerr != nil && !os.IsNotExist(kerr):
		return nil, fmt.Errorf("secrets: %v", kerr)
	case os.IsNotExist(kerr):
		return nil, fmt.Errorf("secrets: the root key %s is missing, but %s exists; restore the key file (nothing was changed)", keyPath, path)
	case os.IsNotExist(ferr):
		return nil, fmt.Errorf("secrets: %s is missing, but the root key %s exists; restore it, or remove the key to start with no secrets (nothing was changed)", path, keyPath)
	}
	aead, err := loadKey(keyPath)
	if err != nil {
		return nil, err
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("secrets: %v", err)
	}
	f := &File{path: path, aead: aead}
	if err := json.Unmarshal(b, &f.data); err != nil || f.data.Format != format {
		return nil, fmt.Errorf("secrets: %s is not a format %d provider file (nothing was changed)", path, format)
	}
	if pt, err := f.open(f.data.Check, checkAAD); err != nil || string(pt) != checkPT {
		return nil, fmt.Errorf("secrets: the root key %s does not open %s: a wrong key (nothing was changed)", keyPath, path)
	}
	if f.data.Values == nil {
		f.data.Values = map[string]string{}
	}
	return f, nil
}

func create(path, keyPath string) (*File, error) {
	k := make([]byte, keyBytes)
	if _, err := rand.Read(k); err != nil {
		return nil, err
	}
	if err := writeSynced(keyPath, []byte(hex.EncodeToString(k)+"\n"), true); err != nil {
		return nil, fmt.Errorf("secrets: writing the root key: %v", err)
	}
	aead, err := newAEAD(k)
	if err != nil {
		return nil, err
	}
	f := &File{path: path, aead: aead, data: fileData{Format: format, Values: map[string]string{}}}
	if f.data.Check, err = f.seal([]byte(checkPT), checkAAD); err != nil {
		return nil, err
	}
	if err := f.save(); err != nil {
		return nil, err
	}
	return f, nil
}

func loadKey(keyPath string) (cipher.AEAD, error) {
	fi, err := os.Stat(keyPath)
	if err != nil {
		return nil, fmt.Errorf("secrets: %v", err)
	}
	if fi.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("secrets: the root key %s has mode %04o; it must be readable by its owner only (chmod 600) (nothing was changed)", keyPath, fi.Mode().Perm())
	}
	b, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, fmt.Errorf("secrets: %v", err)
	}
	k, err := hex.DecodeString(strings.TrimSpace(string(b)))
	if err != nil || len(k) != keyBytes {
		return nil, fmt.Errorf("secrets: the root key %s is not %d hex digits (nothing was changed)", keyPath, 2*keyBytes)
	}
	return newAEAD(k)
}

func newAEAD(k []byte) (cipher.AEAD, error) {
	b, err := aes.NewCipher(k)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(b)
}

// address is where one version's value is kept, and its additional data.
func address(tenant ident.ID, name string, version int64) string {
	return tenant.String() + "/" + name + "/" + strconv.FormatInt(version, 10)
}

func (f *File) seal(pt []byte, aad string) (string, error) {
	nonce := make([]byte, f.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(f.aead.Seal(nonce, nonce, pt, []byte(aad))), nil
}

func (f *File) open(s, aad string) ([]byte, error) {
	b, err := base64.StdEncoding.DecodeString(s)
	n := f.aead.NonceSize()
	if err != nil || len(b) < n {
		return nil, errors.New("malformed")
	}
	return f.aead.Open(nil, b[:n], b[n:], []byte(aad))
}

// ErrNoVersion is a version the provider does not hold.
var ErrNoVersion = errors.New("the provider holds no such version")

// Put keeps value as the given version, replacing what that address held, and syncs the file
// before it returns.
func (f *File) Put(tenant ident.ID, name string, version int64, value []byte) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	a := address(tenant, name, version)
	s, err := f.seal(value, a)
	if err != nil {
		return err
	}
	old, had := f.data.Values[a]
	f.data.Values[a] = s
	if err := f.save(); err != nil {
		if had {
			f.data.Values[a] = old
		} else {
			delete(f.data.Values, a)
		}
		return err
	}
	return nil
}

// Get gives one version's value. Its errors never hold the value.
func (f *File) Get(tenant ident.ID, name string, version int64) ([]byte, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	a := address(tenant, name, version)
	s, ok := f.data.Values[a]
	if !ok {
		return nil, fmt.Errorf("secret %s version %d: %w", name, version, ErrNoVersion)
	}
	pt, err := f.open(s, a)
	if err != nil {
		return nil, fmt.Errorf("secret %s version %d does not open under the root key", name, version)
	}
	return pt, nil
}

func (f *File) save() error {
	b, err := json.Marshal(f.data)
	if err != nil {
		return err
	}
	if err := writeSynced(f.path, b, false); err != nil {
		return fmt.Errorf("secrets: writing %s: %v", f.path, err)
	}
	return nil
}

// writeSynced writes a file with mode 0600 by a synced temporary file and a rename, then syncs
// the directory. With excl it refuses to replace a file that exists.
func writeSynced(path string, b []byte, excl bool) error {
	if excl {
		if _, err := os.Lstat(path); err == nil {
			return fmt.Errorf("%s exists", path)
		}
	}
	tmp := path + ".tmp"
	os.Remove(tmp)
	w, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := w.Write(b); err != nil {
		w.Close()
		return err
	}
	if err := w.Sync(); err != nil {
		w.Close()
		return err
	}
	if err := w.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	d, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
