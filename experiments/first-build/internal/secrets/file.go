// Package secrets is the default secret provider and the paths that use it (plans/home-trial.md,
// slice 4 and "Build log: secrets model"; design.md "Secrets"). The store records that a secret
// exists, its field names, its versions and who changed them; the values live here, encrypted,
// and never in the store, the log or a reply other than `secret reveal`'s.
//
// This is the smallest version of the design's provider. The root key is an owner-only file
// outside the store's directory (DefaultKeyPath), not sealed to the machine; there are no
// recovery shares and no rotation of the root key.
package secrets

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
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
	"syscall"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

const (
	// FileName is the provider's file in the store's directory.
	FileName = "secrets.sealed"
	// AdoptName is an earlier store's sealed file, placed in a fresh store's directory so the
	// fresh store starts under the kept root key and `secret adopt` can take values from it
	// (plans/recoverable.md, A2). It is read, never written.
	AdoptName = "secrets.adopt"
	// RootKeyDir is the root key's default directory when the server runs as root.
	RootKeyDir = "/etc/nextgen"
	// MaxValue is the largest value one field holds; MaxVersion the most one version's
	// fields hold together; MaxFields the most fields a secret has.
	MaxValue   = 64 << 10
	MaxVersion = 256 << 10
	MaxFields  = 64

	// format 2: a version's fields are sealed together under one address. Format 1 held one
	// unnamed value per version; a format 1 file is refused at start (stores are disposable
	// until v0.1.0, so nothing converts it).
	format   = 2
	keyBytes = 32 // AES-256
	checkAAD = "nextgen secrets key check"
	checkPT  = "nextgen secrets"
	// tenantsAAD is the additional data of the sealed map of tenant identity to tenant path.
	tenantsAAD = "nextgen secrets tenants"
)

// File is the default provider: every version's fields sealed together with AES-256-GCM under
// one root key, in one JSON file that is rewritten whole, synced, and renamed into place on
// each write.
//
// Each version is sealed with a fresh random 96-bit nonce from crypto/rand, stored before the
// ciphertext. The plaintext is the version's fields, a JSON object of field name to bytes.
// The additional data is the version's address (tenant identity, name, version), so a sealed
// version moved to another address does not open, and no field can be moved between versions. Random nonces under one key are
// safe to about 2^32 seals, far above what a cluster writes.
type File struct {
	mu    sync.Mutex
	path  string
	aead  cipher.AEAD
	keyID string
	data  fileData
	// ownKey is the key DNS ownership tokens are keyed under, derived from the root key with
	// its own label (OwnershipMAC). The root key itself is not kept.
	ownKey []byte
	// authSeed is the seed of the cluster's authority's key, derived from the root key with
	// its own label (AuthoritySeed). It is held in memory and never written.
	authSeed []byte
	// markKey keys the mark a controller's own secret carries (own.go), derived from the root
	// key with its own label. It is held in memory and never written.
	markKey []byte
	// tenants is the opened map of tenant identity to tenant path (fileData.Tenants).
	tenants map[string]string
	// adopt is an earlier store's sealed file under the same root key, opened read only from
	// AdoptName; nil when the directory holds none. made says this start made the new file.
	adopt *File
	made  bool
}

type fileData struct {
	Format int    `json:"format"`
	KeyID  string `json:"key_id"` // the key the file was made under; each value names its own

	Check  string            `json:"check"`  // checkPT sealed under the key: a wrong key is found at start
	Values map[string]string `json:"values"` // address -> key id ":" base64(nonce | ciphertext)
	// Tenants is the map of tenant identity to tenant path, a JSON object sealed under the key
	// with its own additional data. A value's address names its tenant by identity only, and a
	// fresh store gives every tenant a new identity, so this map is what lets a fresh store
	// find an earlier store's values by tenant path (plans/recoverable.md, A2). The format stays
	// 2: an older build ignores the map and drops it at its next write, and this build fills it
	// again at its next start.
	Tenants string `json:"tenants,omitempty"`
}

// Open opens the provider in dir with the root key at keyPath. On a first start, when
// neither file exists, it makes a new key (mode 0600) and an empty provider file. Every other
// mismatch is refused with one line, and nothing is changed:
//   - the key file is missing but the provider file exists;
//   - the provider file is missing but the key file exists;
//   - the key file is a symbolic link, is owned by another user, is readable by group or
//     others, or is not 64 hex digits;
//   - the key does not open the provider file (a wrong key).
//
// With an earlier store's sealed file in dir as AdoptName, it is opened under the same root key
// at every start, and a wrong key or a damaged file is refused as for the provider file. A
// missing provider file beside a key that exists is then not refused: a new, empty provider
// file is made under that key (a fresh store that keeps its machine's secrets). Without a key,
// AdoptName is refused: a new key would not open it.
func Open(dir, keyPath string) (*File, error) {
	path := filepath.Join(dir, FileName)
	adoptPath := filepath.Join(dir, AdoptName)
	_, ferr := os.Stat(path)
	_, kerr := os.Stat(keyPath)
	_, aerr := os.Stat(adoptPath)
	if aerr != nil && !os.IsNotExist(aerr) {
		return nil, fmt.Errorf("secrets: %v", aerr)
	}
	adopting := aerr == nil
	switch {
	case os.IsNotExist(ferr) && os.IsNotExist(kerr) && adopting:
		return nil, fmt.Errorf("secrets: %s is an earlier store's sealed file, but the root key %s is missing: put the key the earlier store ran with there, or give it with --secret-key; a new key would not open it (nothing was changed)", adoptPath, keyPath)
	case os.IsNotExist(ferr) && os.IsNotExist(kerr):
		return create(path, keyPath)
	case ferr != nil && !os.IsNotExist(ferr):
		return nil, fmt.Errorf("secrets: %v", ferr)
	case kerr != nil && !os.IsNotExist(kerr):
		return nil, fmt.Errorf("secrets: %v", kerr)
	case os.IsNotExist(kerr):
		return nil, fmt.Errorf("secrets: the root key %s is missing, but %s exists; restore the key file (nothing was changed)", keyPath, path)
	case os.IsNotExist(ferr) && !adopting:
		return nil, fmt.Errorf("secrets: %s is missing, but the root key %s exists: restore the sealed file from the same backup as the store; if the key belongs to another store, give this one its own key with --secret-key; to start a fresh store that adopts an earlier store's secrets, put its sealed file in this directory as %s (nothing was changed)", path, keyPath, AdoptName)
	}
	aead, id, dk, err := loadKey(keyPath)
	if err != nil {
		return nil, err
	}
	var old *File
	if adopting {
		b, err := os.ReadFile(adoptPath)
		if err != nil {
			return nil, fmt.Errorf("secrets: %v", err)
		}
		if old, err = parseSealed(b, aead, id); err != nil {
			return nil, fmt.Errorf("secrets: %s, an earlier store's sealed file: %v (nothing was changed)", adoptPath, err)
		}
	}
	if os.IsNotExist(ferr) {
		// A fresh store under the kept key: a new provider file, empty, under the same key.
		f := &File{path: path, aead: aead, keyID: id, ownKey: dk.own, authSeed: dk.auth, markKey: dk.mark, adopt: old, made: true,
			tenants: map[string]string{}, data: fileData{Format: format, KeyID: id, Values: map[string]string{}}}
		if f.data.Check, err = f.seal([]byte(checkPT), checkAAD); err != nil {
			return nil, err
		}
		if err := f.save(); err != nil {
			return nil, err
		}
		return f, nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("secrets: %v", err)
	}
	f := &File{path: path, aead: aead, keyID: id, ownKey: dk.own, authSeed: dk.auth, markKey: dk.mark}
	if err := json.Unmarshal(b, &f.data); err == nil && f.data.Format == 1 {
		return nil, fmt.Errorf("secrets: %s is a format 1 provider file, one unnamed value per version; this release reads format %d, a version's named fields sealed together, and converts nothing: start a fresh store directory and set the secrets again (nothing was changed)", path, format)
	}
	if err := json.Unmarshal(b, &f.data); err != nil || f.data.Format != format || f.data.KeyID == "" {
		return nil, fmt.Errorf("secrets: %s is not a format %d provider file with a key id (nothing was changed)", path, format)
	}
	if f.data.KeyID != id {
		return nil, fmt.Errorf("secrets: %s was sealed under key %s, and the root key %s is key %s: a wrong key; if it belongs to another store, give this one its own --secret-key (nothing was changed)", path, f.data.KeyID, keyPath, id)
	}
	if pt, err := f.open(f.data.Check, checkAAD); err != nil || string(pt) != checkPT {
		return nil, fmt.Errorf("secrets: the root key %s does not open %s: a wrong key (nothing was changed)", keyPath, path)
	}
	if err := f.openTenants(); err != nil {
		return nil, fmt.Errorf("secrets: %s: %v (nothing was changed)", path, err)
	}
	if f.data.Values == nil {
		f.data.Values = map[string]string{}
	}
	f.adopt = old
	return f, nil
}

// openTenants opens the sealed map of tenant identity to tenant path, if the file has one.
func (f *File) openTenants() error {
	f.tenants = map[string]string{}
	if f.data.Tenants == "" {
		return nil
	}
	pt, err := f.open(f.data.Tenants, tenantsAAD)
	if err != nil {
		return errors.New("its map of tenants does not open under the root key")
	}
	if json.Unmarshal(pt, &f.tenants) != nil {
		return errors.New("its map of tenants opens, but is not a map of identity to path")
	}
	return nil
}

// noteTenant records a tenant's path by its identity, in memory; the next save keeps it. The
// caller holds f.mu. It says whether the map changed.
func (f *File) noteTenant(id ident.ID, path string) bool {
	if f.tenants == nil {
		f.tenants = map[string]string{}
	}
	k := id.String()
	if f.tenants[k] == path {
		return false
	}
	f.tenants[k] = path
	return true
}

// KeepTenants records each tenant's path by its identity in the sealed map, and saves the file
// if the map changed. An identity not given keeps its entry: a deleted tenant's values stay in
// the file, and so does its path.
func (f *File) KeepTenants(ts map[ident.ID]string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	changed := false
	for id, p := range ts {
		if f.noteTenant(id, p) {
			changed = true
		}
	}
	if !changed || f.path == "" {
		return nil
	}
	return f.save()
}

func create(path, keyPath string) (*File, error) {
	if err := os.MkdirAll(filepath.Dir(keyPath), 0o700); err != nil {
		return nil, fmt.Errorf("secrets: the root key's directory: %v", err)
	}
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
	dk, err := deriveKeys(k)
	if err != nil {
		return nil, err
	}
	f := &File{path: path, aead: aead, keyID: keyID(k), ownKey: dk.own, authSeed: dk.auth, markKey: dk.mark, tenants: map[string]string{}, data: fileData{Format: format, KeyID: keyID(k), Values: map[string]string{}}}
	if f.data.Check, err = f.seal([]byte(checkPT), checkAAD); err != nil {
		return nil, err
	}
	if err := f.save(); err != nil {
		return nil, err
	}
	return f, nil
}

func loadKey(keyPath string) (cipher.AEAD, string, derived, error) {
	fi, err := os.Lstat(keyPath)
	if err != nil {
		return nil, "", derived{}, fmt.Errorf("secrets: %v", err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return nil, "", derived{}, fmt.Errorf("secrets: the root key %s is a symbolic link; give --secret-key the file itself (nothing was changed)", keyPath)
	}
	if !fi.Mode().IsRegular() {
		return nil, "", derived{}, fmt.Errorf("secrets: the root key %s is not a regular file (nothing was changed)", keyPath)
	}
	if uid, ok := fileOwner(fi); ok && uid != os.Geteuid() {
		return nil, "", derived{}, fmt.Errorf("secrets: the root key %s is owned by user %d, not by the server's user %d (chown it) (nothing was changed)", keyPath, uid, os.Geteuid())
	}
	if fi.Mode().Perm()&0o077 != 0 {
		return nil, "", derived{}, fmt.Errorf("secrets: the root key %s has mode %04o; it must be readable by its owner only (chmod 600) (nothing was changed)", keyPath, fi.Mode().Perm())
	}
	b, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, "", derived{}, fmt.Errorf("secrets: %v", err)
	}
	k, err := hex.DecodeString(strings.TrimSpace(string(b)))
	if err != nil || len(k) != keyBytes {
		return nil, "", derived{}, fmt.Errorf("secrets: the root key %s is not %d hex digits (nothing was changed)", keyPath, 2*keyBytes)
	}
	a, err := newAEAD(k)
	if err != nil {
		return nil, "", derived{}, err
	}
	dk, err := deriveKeys(k)
	return a, keyID(k), dk, err
}

// derived holds the keys derived from the root key at load; the root key itself is not kept.
type derived struct{ own, auth, mark []byte }

func deriveKeys(root []byte) (derived, error) {
	own, err := ownershipKey(root)
	if err != nil {
		return derived{}, err
	}
	auth, err := hkdf.Key(sha512.New384, root, nil, authorityInfo, 48)
	if err != nil {
		return derived{}, err
	}
	mark, err := hkdf.Key(sha256.New, root, nil, markInfo, 32)
	return derived{own: own, auth: auth, mark: mark}, err
}

// authorityInfo is the HKDF label of the cluster's authority's seed (plans/node-link.md,
// decision 1 A). It names the algorithm, so a later ML-DSA authority is a new label and a new
// pin.
const authorityInfo = "nextgen cluster authority, ECDSA P-384, 1"

// AuthoritySeed is 48 bytes derived from the root key by HKDF-SHA-384 under the label
// "nextgen cluster authority, ECDSA P-384, 1": the seed of the cluster's authority's key
// (internal/authority). A restore keeps the root key, so a restored control plane has the same
// authority; a store whose root key is lost has another. It returns a copy; nothing writes it.
func (f *File) AuthoritySeed() []byte { return append([]byte(nil), f.authSeed...) }

// ownershipInfo is the HKDF label of the key DNS ownership tokens are keyed under: this use's
// alone, so the key seals no secret and authenticates nothing else.
const ownershipInfo = "nextgen dns ownership v1"

func ownershipKey(root []byte) ([]byte, error) {
	return hkdf.Key(sha256.New, root, nil, ownershipInfo, 32)
}

// OwnershipMAC is HMAC-SHA-256, under a key derived from the root key by HKDF-SHA-256 with the
// label "nextgen dns ownership v1", over msg. The records controller asks for it; it never
// sees the root key or the derived key. A restore keeps the root key, so the same message
// gives the same MAC after it; a store whose root key is lost gives other MACs.
func (f *File) OwnershipMAC(msg []byte) []byte {
	h := hmac.New(sha256.New, f.ownKey)
	h.Write(msg)
	return h.Sum(nil)
}

// keyID names a root key without revealing it: 16 hex digits of a SHA-256 of a fixed label and
// the key. The sealed file and each value in it name the key they were sealed under, so a
// later rotation can reseal values one at a time, and an old backup says which key it needs.
func keyID(k []byte) string {
	h := sha256.Sum256(append([]byte("nextgen secrets key id\x00"), k...))
	return hex.EncodeToString(h[:8])
}

func fileOwner(fi os.FileInfo) (int, bool) {
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return int(st.Uid), true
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
	return f.keyID + ":" + base64.StdEncoding.EncodeToString(f.aead.Seal(nonce, nonce, pt, []byte(aad))), nil
}

func (f *File) open(s, aad string) ([]byte, error) {
	id, s, ok := strings.Cut(s, ":")
	if !ok {
		return nil, errors.New("malformed")
	}
	if id != f.keyID {
		return nil, fmt.Errorf("sealed under key %s, not the root key %s", id, f.keyID)
	}
	b, err := base64.StdEncoding.DecodeString(s)
	n := f.aead.NonceSize()
	if err != nil || len(b) < n {
		return nil, errors.New("malformed")
	}
	return f.aead.Open(nil, b[:n], b[n:], []byte(aad))
}

// ErrNoVersion is a version the provider does not hold.
var ErrNoVersion = errors.New("the provider holds no such version")

// Put keeps fields as the given version, replacing what that address held, and syncs the file
// before it returns.
func (f *File) Put(tenant ident.ID, name string, version int64, fields map[string][]byte) error {
	pt, err := json.Marshal(fields) // []byte values are base64 inside the sealed plaintext
	if err != nil {
		return err
	}
	defer clear(pt)
	f.mu.Lock()
	defer f.mu.Unlock()
	a := address(tenant, name, version)
	s, err := f.seal(pt, a)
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

// Get gives one version's fields. Its errors never hold a value.
func (f *File) Get(tenant ident.ID, name string, version int64) (map[string][]byte, error) {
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
	defer clear(pt)
	var fields map[string][]byte
	if json.Unmarshal(pt, &fields) != nil {
		return nil, fmt.Errorf("secret %s version %d opens, but is not a set of fields", name, version)
	}
	return fields, nil
}

// Destroy removes one version's value and syncs the file before it returns. The sealed bytes
// leave the file; an earlier copy of the file, such as a backup, still holds them. A version
// the provider does not hold is not an error.
func (f *File) Destroy(tenant ident.ID, name string, version int64) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	a := address(tenant, name, version)
	old, had := f.data.Values[a]
	if !had {
		return nil
	}
	delete(f.data.Values, a)
	if err := f.save(); err != nil {
		f.data.Values[a] = old
		return err
	}
	return nil
}

func (f *File) save() error {
	if len(f.tenants) > 0 {
		pt, err := json.Marshal(f.tenants)
		if err != nil {
			return err
		}
		if f.data.Tenants, err = f.seal(pt, tenantsAAD); err != nil {
			return err
		}
	}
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

// DefaultKeyPath is where the root key lives when --secret-key is not given: never in the
// store's directory, so a copy of the store is never a copy of the key. Its file is named for
// the store's directory, secrets-<12 hex digits>.key, so two stores on one machine never
// share a key by accident; a store moved to another directory is refused until it is given
// its key with --secret-key.
//   - run as root: in /etc/nextgen, a directory of mode 0700;
//   - otherwise: in $XDG_CONFIG_HOME/nextgen (default ~/.config/nextgen).
func DefaultKeyPath(storeDir string) (string, error) {
	base := ""
	if os.Geteuid() == 0 {
		base = RootKeyDir
	} else if base = os.Getenv("XDG_CONFIG_HOME"); base != "" {
		base = filepath.Join(base, "nextgen")
	}
	if base == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", fmt.Errorf("secrets: no home directory for the root key; give --secret-key: %v", err)
		}
		base = filepath.Join(home, ".config", "nextgen")
	}
	abs, err := filepath.Abs(storeDir)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(abs))
	return filepath.Join(base, "secrets-"+hex.EncodeToString(sum[:6])+".key"), nil
}

// Has says whether the provider holds a value at this version, without opening it.
func (f *File) Has(tenant ident.ID, name string, version int64) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	_, ok := f.data.Values[address(tenant, name, version)]
	return ok
}
