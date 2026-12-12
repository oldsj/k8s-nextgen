package main

import (
	"bytes"
	"sync"

	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// backupKeyHook is the session's BackupKey (plans/lose-the-machine.md, L6, the join L1 left
// open): a backup or restore order to a node at protocol 14 carries the volume's repository key,
// derived from the root key by tenant path and volume name (internal/secrets/backupkey.go), and
// the root key's identifier, which the node tags each backup with.
//
// The root key is read from its file at the first order of each volume, used for that one
// derivation and cleared; the volume's key is then kept in memory for the server's life, as the
// secret provider keeps its other derived keys. The secret provider does not hold the root key
// itself (internal/secrets/file.go) and has no method that derives a repository key, so the
// file is read here. The caller clears the copy it is given.
func backupKeyHook(keyPath string) func(tenantPath, volume string) ([]byte, string, error) {
	type kept struct {
		key []byte
		id  string
	}
	var mu sync.Mutex
	keys := map[string]kept{}
	return func(tenantPath, volume string) ([]byte, string, error) {
		mu.Lock()
		defer mu.Unlock()
		name := tenantPath + "\x00" + volume
		k, ok := keys[name]
		if !ok {
			root, id, err := readRootKey(keyPath)
			if err != nil {
				return nil, "", err
			}
			key, err := secrets.BackupRepoKey(root, tenantPath, volume)
			clear(root)
			if err != nil {
				return nil, "", err
			}
			k = kept{key: key, id: id}
			keys[name] = k
		}
		return bytes.Clone(k.key), k.id, nil
	}
}
