package image

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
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
	var ref string
	setup := func(t *testing.T) (Cache, string) {
		cache := t.TempDir()
		cfg := put(t, cache, "application/vnd.oci.image.config.v1+json", []byte(`{"rootfs":{}}`))
		z := put(t, cache, "application/vnd.oci.image.layer.v1.tar+zstd", []byte("zstd"))
		d := putManifest(t, cache, manifest{Config: cfg, Layers: []descriptor{z}})
		ref = "ghcr.io/example/zstd@" + d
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

// TestUnpackBoundToDigest: the unpack is bound to the digest the pull returned. A name
// pointed at another image before a start (the pull skipped) or between the pull and the
// unpack is refused with both digests; a blob that does not hash to its digest is refused
// before umoci runs; a reference to an index takes the manifest the kept index lists.
func TestUnpackBoundToDigest(t *testing.T) {
	cache := t.TempDir()
	img := func(mark string) string {
		cfg := put(t, cache, "application/vnd.oci.image.config.v1+json", []byte(`{"rootfs":{"mark":"`+mark+`"}}`))
		l := put(t, cache, gzipLayer, []byte("layer "+mark))
		return putManifest(t, cache, manifest{Config: cfg, Layers: []descriptor{l}})
	}
	a, b := img("a"), img("b")
	ran := filepath.Join(t.TempDir(), "ran")
	umoci := filepath.Join(t.TempDir(), "umoci")
	if err := os.WriteFile(umoci, []byte("#!/bin/sh\necho \"$@\" >> "+ran+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	c := Cache{Dir: cache, Skopeo: "/nonexistent/skopeo", Umoci: umoci}
	refA := "example.invalid/x@" + a
	bundle := filepath.Join(t.TempDir(), "bundle")
	both := func(what string, err error, d1, d2 string) {
		t.Helper()
		var rf *Refused
		if !errors.As(err, &rf) || !strings.Contains(err.Error(), d1) || !strings.Contains(err.Error(), d2) {
			t.Fatalf("%s: %v, want refused with %s and %s", what, err, d1, d2)
		}
	}
	putIndex(t, cache, tag(refA), a)
	if d, cached, err := c.Pull(refA); err != nil || !cached || d != a {
		t.Fatalf("Pull = %s %v %v, want %s from the cache", d, cached, err, a)
	}
	putIndex(t, cache, tag(refA), b)
	if err := c.UnpackDigest(refA, a, bundle); err == nil {
		t.Fatal("UnpackDigest: no refusal with the name pointed at another image between the pull and the unpack")
	} else {
		both("between the pull and the unpack", err, a, b)
	}
	_, _, err := c.Pull(refA)
	both("the pull skipped", err, a, b)
	if _, err := os.Stat(ran); !os.IsNotExist(err) {
		t.Fatal("umoci ran for a refused start")
	}
	putIndex(t, cache, tag(refA), a)
	if err := c.UnpackDigest(refA, a, bundle); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(cache, viewDir)); !os.IsNotExist(err) {
		t.Fatalf("the layout made for the unpack is left: %v", err)
	}
	var m manifest
	mb, _ := os.ReadFile(blobPath(cache, a))
	json.Unmarshal(mb, &m)
	lp := blobPath(cache, m.Layers[0].Digest)
	lb, _ := os.ReadFile(lp)
	lb[0] ^= 1
	os.WriteFile(lp, lb, 0o644)
	os.Remove(ran)
	err = c.UnpackDigest(refA, a, bundle)
	both("a blob flipped", err, m.Layers[0].Digest, sum(lb))
	if _, err := os.Stat(ran); !os.IsNotExist(err) {
		t.Fatal("umoci ran on a blob that does not hash to its digest")
	}
	idx, _ := json.Marshal(map[string]any{"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json",
		"manifests": []any{map[string]any{"digest": b, "platform": map[string]string{"os": "linux", "architecture": runtime.GOARCH}}}})
	i := put(t, cache, "", idx).Digest
	refI := "example.invalid/x@" + i
	putIndex(t, cache, tag(refI), b)
	if d, _, err := c.Pull(refI); err != nil || d != b {
		t.Fatalf("Pull of an index = %s %v, want %s, the manifest it lists", d, err, b)
	}
	putIndex(t, cache, tag(refI), a)
	_, _, err = c.Pull(refI)
	both("a manifest the index does not list", err, a, i)

	// A Docker manifest list naming a Docker image manifest, kept as served (--preserve-digests):
	// taken from the cache, and umoci given an OCI manifest of the same config and layer blobs.
	dcfg := put(t, cache, "application/vnd.docker.container.image.v1+json", []byte(`{"config":{"User":"1000"},"rootfs":{}}`))
	dl := put(t, cache, "application/vnd.docker.image.rootfs.diff.tar.gzip", []byte("docker layer"))
	dm := putManifest(t, cache, manifest{MediaType: dockerManifest, Config: dcfg, Layers: []descriptor{dl}})
	list, _ := json.Marshal(map[string]any{"schemaVersion": 2, "mediaType": dockerList,
		"manifests": []any{map[string]any{"mediaType": dockerManifest, "digest": dm, "platform": map[string]string{"os": "linux", "architecture": runtime.GOARCH}}}})
	refL := "example.invalid/x@" + put(t, cache, "", list).Digest
	putIndex(t, cache, tag(refL), dm)
	seen := filepath.Join(t.TempDir(), "seen")
	os.WriteFile(umoci, []byte("#!/bin/sh\nd=${3%:image}\nh=$(sed 's/.*sha256:\\([0-9a-f]*\\).*/\\1/' $d/index.json)\ncat $d/blobs/sha256/$h > "+seen+"\n"), 0o755)
	if d, _, err := c.Pull(refL); err != nil || d != dm {
		t.Fatalf("Pull of a Docker manifest list = %s %v, want %s, the manifest it lists", d, err, dm)
	}
	if err := c.UnpackDigest(refL, dm, bundle); err != nil {
		t.Fatalf("UnpackDigest of a Docker image manifest: %v", err)
	}
	var o manifest
	ob, _ := os.ReadFile(seen)
	if json.Unmarshal(ob, &o) != nil || o.MediaType != ociManifest || o.Config.Digest != dcfg.Digest || len(o.Layers) != 1 ||
		o.Layers[0].Digest != dl.Digest || o.Layers[0].MediaType != gzipLayer {
		t.Fatalf("umoci was given %s, want an OCI manifest of config %s and layer %s", ob, dcfg.Digest, dl.Digest)
	}
}

// TestUnvouchedIsAMiss: a cache an older agent filled holds, under a reference to an index by
// digest, the manifest skopeo chose and no index. That is a miss: the reference is pulled again.
// With the registry unreachable the start fails saying both, and the cache is left as it was, so
// the next start tries again; with the registry back the pull keeps the index.
func TestUnvouchedIsAMiss(t *testing.T) {
	cache := t.TempDir()
	cfg := put(t, cache, "application/vnd.oci.image.config.v1+json", []byte(`{"rootfs":{}}`))
	l := put(t, cache, gzipLayer, []byte("layer"))
	m := putManifest(t, cache, manifest{Config: cfg, Layers: []descriptor{l}})
	idx, _ := json.Marshal(map[string]any{"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json",
		"manifests": []any{map[string]any{"digest": m, "platform": map[string]string{"os": "linux", "architecture": runtime.GOARCH}}}})
	i := sum(idx)
	ref := "example.invalid/x@" + i
	putIndex(t, cache, tag(ref), m)
	// skopeo, played by a script: inspect prints the index, or fails while the file down exists;
	// copy writes the layout's index.json naming m under the reference, as skopeo would.
	fx := t.TempDir()
	os.WriteFile(filepath.Join(fx, "index"), idx, 0o644)
	lay, _ := os.ReadFile(filepath.Join(cache, "index.json"))
	os.WriteFile(filepath.Join(fx, "layout"), lay, 0o644)
	sk := filepath.Join(fx, "skopeo")
	os.WriteFile(sk, []byte("#!/bin/sh\necho \"$1\" >> "+fx+"/calls\n"+
		"[ -e "+fx+"/down ] && { echo 'dial tcp: connection refused' >&2; exit 1; }\n"+
		"case $1 in inspect) cat "+fx+"/index ;; copy) cp "+fx+"/layout "+cache+"/index.json ;; esac\n"), 0o755)
	var lines []string
	c := Cache{Dir: cache, Skopeo: sk, Logf: func(f string, a ...any) { lines = append(lines, fmt.Sprintf(f, a...)) }}

	os.WriteFile(filepath.Join(fx, "down"), nil, 0o644)
	for n := 1; n <= 2; n++ {
		_, _, err := c.Pull(ref)
		var rf *Refused
		if err == nil || errors.As(err, &rf) {
			t.Fatalf("attempt %d with the registry down: %v, want a failed pull, not a refusal", n, err)
		}
		for _, w := range []string{m, i, "cannot vouch for it", "the pull failed", "connection refused"} {
			if !strings.Contains(err.Error(), w) {
				t.Fatalf("attempt %d: %v, want %q in it", n, err, w)
			}
		}
		if _, err := os.Stat(blobPath(cache, i)); !os.IsNotExist(err) || c.Digest(ref) != m {
			t.Fatalf("attempt %d left the cache changed: index kept %v, name holds %s", n, err == nil, c.Digest(ref))
		}
	}
	calls, _ := os.ReadFile(filepath.Join(fx, "calls"))
	if string(calls) != "inspect\ninspect\n" {
		t.Fatalf("skopeo calls %q, want one inspect for each attempt", calls)
	}

	os.Remove(filepath.Join(fx, "down"))
	d, cached, err := c.Pull(ref)
	if err != nil || cached || d != m {
		t.Fatalf("Pull with the registry back = %s %v %v, want %s pulled again", d, cached, err, m)
	}
	if _, err := os.Stat(blobPath(cache, i)); err != nil {
		t.Fatalf("the index was not kept: %v", err)
	}
	if len(lines) != 1 || !strings.Contains(lines[0], "could not vouch") || !strings.Contains(lines[0], "pulled it again") {
		t.Fatalf("log lines %q, want one saying the cache could not vouch and it was pulled again", lines)
	}
	if d, cached, err := c.Pull(ref); err != nil || !cached || d != m {
		t.Fatalf("the next Pull = %s %v %v, want %s from the cache", d, cached, err, m)
	}
}
