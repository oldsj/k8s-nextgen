package secrets

import (
	"encoding/hex"
	"testing"
)

// The fixed vector was computed by a separate implementation of RFC 5869 (Python's hmac and
// hashlib), not by this package: a change to the labels, the encoding or the steps breaks it,
// and every backup made before the change would no longer open.
func TestBackupRepoKeyVector(t *testing.T) {
	root := make([]byte, 32)
	for i := range root {
		root[i] = byte(i)
	}
	k, err := BackupRepoKey(root, "root/home", "pg-data")
	if err != nil {
		t.Fatal(err)
	}
	if got, want := hex.EncodeToString(k), "36d5910d5abae56b6c2107006fb5101557dd9a5dbe1e91ed371689d58925d422"; got != want {
		t.Fatalf("volume key %s, want %s", got, want)
	}
	if got, want := BackupKeyID(k), "6fb0d8fe68d78afb"; got != want {
		t.Fatalf("volume key id %s, want %s", got, want)
	}
	s, err := BackupStoreKey(root)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := hex.EncodeToString(s), "a6e6dd4c86878c36b44ad138e2b02ad95542a1ba7c892393ece552a459dca5ec"; got != want {
		t.Fatalf("store key %s, want %s", got, want)
	}
	// Another name, another path, and a split of the same bytes between path and name each give
	// another key.
	for _, c := range [][2]string{{"root/home", "pg-dump"}, {"root/work", "pg-data"}, {"root/homep", "g-data"}} {
		o, err := BackupRepoKey(root, c[0], c[1])
		if err != nil {
			t.Fatal(err)
		}
		if hex.EncodeToString(o) == hex.EncodeToString(k) {
			t.Fatalf("%s/%s has the key of root/home/pg-data", c[0], c[1])
		}
	}
	if _, err := BackupRepoKey(root, "root/home", ""); err == nil {
		t.Fatal("an empty volume name was given a key")
	}
}
