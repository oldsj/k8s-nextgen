package secrets

import (
	"context"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Unopened is one version the store names whose value the provider does not give back:
// missing from the sealed file, or there but not opening under the root key.
type Unopened struct {
	Tenant  string // the tenant's path
	Name    string
	Version int64
	Missing bool   // the sealed file does not hold it
	Why     string // for one that is held: never a value
}

// OpenAll opens every version the store names, in every tenant, with the root key, and
// throws each value away. It returns how many opened and each that did not. A destroyed
// version is not expected and not counted. It writes nothing, to the store or the provider:
// `nextgen restore` runs it on a copy before anything is put in place, where the server's own
// check (Missing, then R0501) runs only once the server takes changes, and opens no value.
func (s *Service) OpenAll(ctx context.Context) (opened int, bad []Unopened, err error) {
	err = s.each(ctx, func(t store.Tenant, o store.Object, _ int64, versions []view.SecretVersion) {
		for _, x := range versions {
			if x.DestroyedAt != "" {
				continue
			}
			fields, gerr := s.Provider.Get(t.ID, o.Name, x.N)
			switch {
			case gerr == nil:
				clearAll(fields)
				opened++
			case errors.Is(gerr, ErrNoVersion):
				bad = append(bad, Unopened{Tenant: t.Path, Name: o.Name, Version: x.N, Missing: true})
			default:
				bad = append(bad, Unopened{Tenant: t.Path, Name: o.Name, Version: x.N, Why: gerr.Error()})
			}
		}
	})
	return opened, bad, err
}

// Empty is a provider that holds nothing and opens nothing: what a backup without a sealed
// file gives. Get answers ErrNoVersion for every version.
func Empty() *File { return &File{data: fileData{Values: map[string]string{}}} }

// RootKey reads a root key from the bytes of its file: 64 hex digits. It returns the key and
// its id. It does not ask who owns the file: `nextgen restore` reads the owner's own copy,
// once, and keeps it in memory only.
func RootKey(b []byte) (key []byte, id string, err error) {
	k, err := hex.DecodeString(strings.TrimSpace(string(b)))
	if err != nil || len(k) != keyBytes {
		clear(k)
		return nil, "", fmt.Errorf("not a root key: not %d hex digits", 2*keyBytes)
	}
	return k, keyID(k), nil
}

// OpenSealed opens a sealed file from its bytes with a root key held in memory, for reading
// only: it has no path and is never saved. `nextgen restore` reads a backup's sealed file
// this way, so the key is written nowhere. The refusals are Open's.
func OpenSealed(sealed, key []byte) (*File, error) {
	aead, err := newAEAD(key)
	if err != nil {
		return nil, err
	}
	return parseSealed(sealed, aead, keyID(key))
}

// parseSealed reads a sealed file's bytes under a key already loaded, for reading only: it has
// no path and is never saved.
func parseSealed(sealed []byte, aead cipher.AEAD, id string) (*File, error) {
	f := &File{aead: aead, keyID: id}
	if err := json.Unmarshal(sealed, &f.data); err != nil || f.data.Format != format || f.data.KeyID == "" {
		return nil, fmt.Errorf("the sealed file is not a format %d provider file with a key id", format)
	}
	if f.data.KeyID != f.keyID {
		return nil, fmt.Errorf("the sealed file was sealed under key %s, and the key given is key %s: a wrong key", f.data.KeyID, f.keyID)
	}
	if pt, err := f.open(f.data.Check, checkAAD); err != nil || string(pt) != checkPT {
		return nil, fmt.Errorf("the key given does not open the sealed file: a wrong key")
	}
	if err := f.openTenants(); err != nil {
		return nil, fmt.Errorf("the sealed file opens, but %v", err)
	}
	if f.data.Values == nil {
		f.data.Values = map[string]string{}
	}
	return f, nil
}

// backupMACInfo is the HKDF label of the key that authenticates a backup's MANIFEST. It is
// this use's alone: the derived key seals no secret and the root key is never used as a MAC key.
const backupMACInfo = "nextgen backup manifest v1"

// BackupMAC is the MAC of a backup's MANIFEST: HMAC-SHA-256 under a key derived from the
// root key by HKDF-SHA-256 with its own label. The root key is never in a backup, so whoever
// can write a backup's directory cannot make a MANIFEST that verifies.
func BackupMAC(key, manifest []byte) ([]byte, error) {
	mk, err := hkdf.Key(sha256.New, key, nil, backupMACInfo, 32)
	if err != nil {
		return nil, err
	}
	defer clear(mk)
	h := hmac.New(sha256.New, mk)
	h.Write(manifest)
	return h.Sum(nil), nil
}
