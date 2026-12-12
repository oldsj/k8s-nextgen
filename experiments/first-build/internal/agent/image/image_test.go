package image

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// put writes b as a blob of the layout in dir and returns its descriptor.
func put(t *testing.T, dir, mediaType string, b []byte) descriptor {
	t.Helper()
	h := sha256.Sum256(b)
	d := "sha256:" + hex.EncodeToString(h[:])
	if err := os.MkdirAll(filepath.Join(dir, "blobs", "sha256"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(blobPath(dir, d), b, 0o644); err != nil {
		t.Fatal(err)
	}
	return descriptor{MediaType: mediaType, Digest: d, Size: int64(len(b))}
}

func putManifest(t *testing.T, dir string, m manifest) string {
	t.Helper()
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return put(t, dir, "", b).Digest
}

// TestGzipCopyGuard: a gzip copy is taken only with the image's config and as many
// layers, each gzip. What it holds inside each layer is umoci's to check, against
// the config's diff_ids.
func TestGzipCopyGuard(t *testing.T) {
	dir := t.TempDir()
	cfg := put(t, dir, "application/vnd.oci.image.config.v1+json", []byte(`{"rootfs":{"diff_ids":["a","b"]}}`))
	other := put(t, dir, "application/vnd.oci.image.config.v1+json", []byte(`{"rootfs":{"diff_ids":["c","d"]}}`))
	z1 := put(t, dir, "application/vnd.oci.image.layer.v1.tar+zstd", []byte("zstd one"))
	z2 := put(t, dir, "application/vnd.oci.image.layer.v1.tar+zstd", []byte("zstd two"))
	g1 := put(t, dir, gzipLayer, []byte("gzip one"))
	g2 := put(t, dir, gzipLayer, []byte("gzip two"))
	orig := manifest{Config: cfg, Layers: []descriptor{z1, z2}}
	if !hasZstd(orig) {
		t.Fatal("hasZstd: false for zstd layers")
	}
	if hasZstd(manifest{Config: cfg, Layers: []descriptor{g1, g2}}) {
		t.Fatal("hasZstd: true for gzip layers")
	}
	for _, c := range []struct {
		name string
		m    manifest
		ok   bool
	}{
		{"the copy", manifest{Config: cfg, Layers: []descriptor{g1, g2}}, true},
		{"another config", manifest{Config: other, Layers: []descriptor{g1, g2}}, false},
		{"a layer short", manifest{Config: cfg, Layers: []descriptor{g1}}, false},
		{"a layer left zstd", manifest{Config: cfg, Layers: []descriptor{g1, z2}}, false},
		{"a short blob", manifest{Config: cfg, Layers: []descriptor{g1, {MediaType: gzipLayer, Digest: g2.Digest, Size: g2.Size + 1}}}, false},
	} {
		err := sameImage(orig, dir, putManifest(t, dir, c.m))
		if (err == nil) != c.ok {
			t.Errorf("%s: sameImage = %v, want ok %v", c.name, err, c.ok)
		}
	}
}

func putIndex(t *testing.T, dir, name, digest string) {
	t.Helper()
	b, err := json.Marshal(map[string]any{"schemaVersion": 2, "manifests": []any{map[string]any{
		"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": digest,
		"annotations": map[string]string{"org.opencontainers.image.ref.name": name}}}})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "index.json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
}

// TestRefusedCopyRemoved: a gzip copy that passes sameImage but that umoci refuses (a
// blob's bytes changed with its size intact) is removed, so the next start makes it
// again; one that umoci takes is kept. A copy reached through a link is not removed.
func TestRefusedCopyRemoved(t *testing.T) {
	const ref = "ghcr.io/example/zstd@sha256:00"
	setup := func(t *testing.T) (Cache, string) {
		cache := t.TempDir()
		cfg := put(t, cache, "application/vnd.oci.image.config.v1+json", []byte(`{"rootfs":{}}`))
		z := put(t, cache, "application/vnd.oci.image.layer.v1.tar+zstd", []byte("zstd"))
		d := putManifest(t, cache, manifest{Config: cfg, Layers: []descriptor{z}})
		putIndex(t, cache, tag(ref), d)
		cp := filepath.Join(cache, gzipDir, d[len("sha256:"):])
		put(t, cp, cfg.MediaType, []byte(`{"rootfs":{}}`))
		g := put(t, cp, gzipLayer, []byte("gzip"))
		putIndex(t, cp, "gzip", putManifest(t, cp, manifest{Config: cfg, Layers: []descriptor{g}}))
		return Cache{Dir: cache, Skopeo: "/nonexistent/skopeo"}, cp
	}
	// umoci, played by a script that exits with code.
	umoci := func(t *testing.T, code string) string {
		p := filepath.Join(t.TempDir(), "umoci")
		if err := os.WriteFile(p, []byte("#!/bin/sh\necho 'unpack manifest: layer x: diffid mismatch' >&2\nexit "+code+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		return p
	}
	t.Run("refused", func(t *testing.T) {
		c, cp := setup(t)
		c.Umoci = umoci(t, "1")
		err := c.Unpack(ref, filepath.Join(t.TempDir(), "bundle"))
		if err == nil || !strings.Contains(err.Error(), "was refused by umoci and removed") || !strings.Contains(err.Error(), "diffid mismatch") {
			t.Fatalf("Unpack = %v, want the copy refused and removed, with umoci's words", err)
		}
		if _, err := os.Lstat(cp); !os.IsNotExist(err) {
			t.Fatalf("the refused copy is still there: %v", err)
		}
	})
	t.Run("taken", func(t *testing.T) {
		c, cp := setup(t)
		c.Umoci = umoci(t, "0")
		if err := c.Unpack(ref, filepath.Join(t.TempDir(), "bundle")); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(filepath.Join(cp, "index.json")); err != nil {
			t.Fatalf("the copy umoci took was removed: %v", err)
		}
	})
	t.Run("link", func(t *testing.T) {
		c, cp := setup(t)
		elsewhere := filepath.Join(t.TempDir(), "elsewhere")
		if err := os.Rename(filepath.Join(c.Dir, gzipDir), elsewhere); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(elsewhere, filepath.Join(c.Dir, gzipDir)); err != nil {
			t.Fatal(err)
		}
		c.Umoci = umoci(t, "1")
		err := c.Unpack(ref, filepath.Join(t.TempDir(), "bundle"))
		if err == nil || !strings.Contains(err.Error(), "could not be removed") {
			t.Fatalf("Unpack = %v, want the copy not removed through a link", err)
		}
		if _, err := os.Stat(filepath.Join(elsewhere, filepath.Base(cp), "index.json")); err != nil {
			t.Fatalf("a folder reached through the link was removed: %v", err)
		}
	})
}
