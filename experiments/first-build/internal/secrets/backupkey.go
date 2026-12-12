package secrets

import (
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"strings"
)

// The keys of backup repositories (plans/lose-the-machine.md, decision 2 and slice L0b). Each
// volume's repository at the backup target has its own key, and the store's own repository has
// another. All are derived from the root key in two steps of HKDF-SHA-256 with no salt:
//
//	base   = HKDF(root, info "nextgen backup repositories v1")
//	volume = HKDF(base, info "volume" 0x00 len16(path) path len16(name) name)
//	store  = HKDF(base, info "store")
//
// len16 is a two-byte big-endian length, so no two (path, name) pairs give the same info. The
// path is the tenant's path, not its identity: a fresh store gives every tenant a new identity
// (plans/recoverable.md, fact 9), and a volume's backups must open under the same key after it.
// The base is its own step so that a holder of the base alone (a later control plane that keeps
// it in place of the root key, as it keeps its other derived keys) can make every repository's
// key and open no secret.
//
// Each output is a pseudo-random function of its input under the key it is derived from. A
// leaked volume key gives neither the base nor the root key (that is inverting HMAC-SHA-256),
// and so no other volume's key and no secret. The cost: whoever holds the root key, or the base,
// holds every repository's key, and a node that writes a volume's backups can read them.
const (
	backupBaseInfo  = "nextgen backup repositories v1"
	backupKeyIDInfo = "nextgen backup repository key id\x00"
	// BackupKeyBytes is the length of a repository's key. restic is given it as 64 hex digits.
	BackupKeyBytes = 32
)

func backupBase(root []byte) ([]byte, error) {
	if len(root) != keyBytes {
		return nil, fmt.Errorf("a root key is %d bytes, not %d", keyBytes, len(root))
	}
	return hkdf.Key(sha256.New, root, nil, backupBaseInfo, 32)
}

// BackupRepoKey is the key of the repository that holds the backups of the volume name in the
// tenant at path tenantPath. The same root key, path and name give the same key on any machine;
// a different name or path gives another. It refuses an empty path or name, and either one past
// 65535 bytes. The caller clears the key when it is done with it.
func BackupRepoKey(root []byte, tenantPath, name string) ([]byte, error) {
	if tenantPath == "" || name == "" {
		return nil, fmt.Errorf("a backup repository's key needs a tenant path and a volume name")
	}
	if len(tenantPath) > 0xffff || len(name) > 0xffff || strings.ContainsRune(tenantPath+name, 0) {
		return nil, fmt.Errorf("a tenant path or volume name that long, or holding a zero byte, names no volume")
	}
	base, err := backupBase(root)
	if err != nil {
		return nil, err
	}
	defer clear(base)
	info := make([]byte, 0, 11+len(tenantPath)+len(name))
	info = append(info, "volume\x00"...)
	info = binary.BigEndian.AppendUint16(info, uint16(len(tenantPath)))
	info = append(info, tenantPath...)
	info = binary.BigEndian.AppendUint16(info, uint16(len(name)))
	info = append(info, name...)
	return hkdf.Key(sha256.New, base, nil, string(info), BackupKeyBytes)
}

// BackupStoreKey is the key of the store's own repository at the backup target.
func BackupStoreKey(root []byte) ([]byte, error) {
	base, err := backupBase(root)
	if err != nil {
		return nil, err
	}
	defer clear(base)
	return hkdf.Key(sha256.New, base, nil, "store", BackupKeyBytes)
}

// BackupKeyID names a repository's key without revealing it: 16 hex digits of a SHA-256 of a
// fixed label and the key. Two machines that derive the same key print the same identifier.
func BackupKeyID(k []byte) string {
	h := sha256.Sum256(append([]byte(backupKeyIDInfo), k...))
	return hex.EncodeToString(h[:8])
}
