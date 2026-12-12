// Package image pulls OCI images with skopeo into one shared OCI layout and
// unpacks them with umoci into a bundle (plans/stage4.md, "Running an
// execution", step 4). Checked against skopeo 1.13.3 and umoci 0.4.7.
//
// umoci 0.4.7 reads gzip and uncompressed layers only. An image with a zstd
// layer is pulled as it is, so the layout holds the manifest the registry
// served under the digest skopeo checked, and it is unpacked from a copy made
// on the node with the same config and its layers in gzip (plans/home-cluster.md,
// "Build log: 4.2").
package image

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

// Cache is an OCI layout shared across runs and executions.
type Cache struct {
	Dir    string
	Skopeo string // "" is "skopeo"
	Umoci  string // "" is "umoci"
}

// Qualify turns a short reference into one skopeo resolves without a
// registries.conf search list: busybox:1.37 is docker.io/library/busybox:1.37.
func Qualify(ref string) string {
	first, _, hasSlash := strings.Cut(ref, "/")
	switch {
	case !hasSlash:
		return "docker.io/library/" + ref
	case !strings.ContainsAny(first, ".:") && first != "localhost":
		return "docker.io/" + ref
	}
	return ref
}

// tag is the layout's name for a reference.
func tag(ref string) string {
	h := sha256.Sum256([]byte(Qualify(ref)))
	return hex.EncodeToString(h[:])[:32]
}

// lock takes the cache's lock, across processes: umoci reads what skopeo writes.
func (c Cache) lock() (func(), error) {
	if err := os.MkdirAll(c.Dir, 0o755); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(filepath.Join(c.Dir, ".lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		f.Close()
		return nil, err
	}
	return func() { f.Close() }, nil
}

// Digest is the manifest digest the layout holds for ref, or "".
func (c Cache) Digest(ref string) string { return layoutDigest(c.Dir, tag(ref)) }

// layoutDigest is the manifest digest the layout in dir holds under name, or "".
func layoutDigest(dir, name string) string {
	b, err := os.ReadFile(filepath.Join(dir, "index.json"))
	if err != nil {
		return ""
	}
	var idx struct {
		Manifests []struct {
			Digest      string            `json:"digest"`
			Annotations map[string]string `json:"annotations"`
		} `json:"manifests"`
	}
	if json.Unmarshal(b, &idx) != nil {
		return ""
	}
	for _, m := range idx.Manifests {
		if m.Annotations["org.opencontainers.image.ref.name"] == name {
			return m.Digest
		}
	}
	return ""
}

// Pull copies ref into the layout unless it is already there. It returns the
// manifest digest and whether the image was cached.
func (c Cache) Pull(ref string) (digest string, cached bool, err error) {
	unlock, err := c.lock()
	if err != nil {
		return "", false, err
	}
	defer unlock()
	if d := c.Digest(ref); d != "" && c.check(d) == nil {
		return d, true, nil
	}
	// skopeo does not sync what it writes. After a power cut the layout can hold empty
	// or short files: index.json, oci-layout or blobs. When the layout does not parse,
	// or ref's image in it is short, start the cache again. Its images are pulled again.
	if c.damaged() || c.Digest(ref) != "" {
		if err := c.reset(); err != nil {
			return "", false, err
		}
	}
	if err := run(or(c.Skopeo, "skopeo"), "copy", "--retry-times", "2",
		"docker://"+Qualify(ref), "oci:"+c.Dir+":"+tag(ref)); err != nil {
		return "", false, err
	}
	d := c.Digest(ref)
	if d == "" {
		return "", false, fmt.Errorf("skopeo copy %s: no manifest in the layout afterwards", ref)
	}
	if err := c.check(d); err != nil {
		return "", false, fmt.Errorf("skopeo copy %s: %v", ref, err)
	}
	// The pull is on disk before any execution uses it.
	if err := syncfs(c.Dir); err != nil {
		return "", false, err
	}
	return d, false, nil
}

// damaged is whether the layout's own files exist but do not parse.
func (c Cache) damaged() bool {
	for _, f := range []string{"oci-layout", "index.json"} {
		b, err := os.ReadFile(filepath.Join(c.Dir, f))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil || !json.Valid(b) {
			return true
		}
	}
	return false
}

// check is whether the manifest with digest d and every blob it names are whole:
// the manifest by its hash, the config and layers by their sizes.
func (c Cache) check(d string) error {
	_, err := readManifest(c.Dir, d)
	return err
}

type descriptor struct {
	MediaType string `json:"mediaType"`
	Digest    string `json:"digest"`
	Size      int64  `json:"size"`
}

type manifest struct {
	Config descriptor   `json:"config"`
	Layers []descriptor `json:"layers"`
}

func blobPath(dir, dg string) string {
	alg, hex, _ := strings.Cut(dg, ":")
	return filepath.Join(dir, "blobs", alg, hex)
}

// readManifest reads the manifest with digest d from the layout in dir and checks that
// it and every blob it names are whole, as check does.
func readManifest(dir, d string) (manifest, error) {
	var m manifest
	b, err := os.ReadFile(blobPath(dir, d))
	if err != nil {
		return m, err
	}
	if h := sha256.Sum256(b); "sha256:"+hex.EncodeToString(h[:]) != d {
		return m, fmt.Errorf("manifest %s does not match its hash", d)
	}
	if err := json.Unmarshal(b, &m); err != nil {
		return m, fmt.Errorf("manifest %s: %v", d, err)
	}
	for _, x := range append([]descriptor{m.Config}, m.Layers...) {
		fi, err := os.Stat(blobPath(dir, x.Digest))
		if err != nil {
			return m, err
		}
		if fi.Size() != x.Size {
			return m, fmt.Errorf("blob %s is %d bytes, not %d", x.Digest, fi.Size(), x.Size)
		}
	}
	return m, nil
}

// reset empties the cache but for its lock, which the caller holds.
func (c Cache) reset() error {
	es, err := os.ReadDir(c.Dir)
	if err != nil {
		return err
	}
	for _, e := range es {
		if e.Name() == ".lock" {
			continue
		}
		if err := os.RemoveAll(filepath.Join(c.Dir, e.Name())); err != nil {
			return err
		}
	}
	return nil
}

// Unpack unpacks ref into a fresh bundle directory.
func (c Cache) Unpack(ref, bundle string) error {
	unlock, err := c.lock()
	if err != nil {
		return err
	}
	defer unlock()
	os.RemoveAll(bundle)
	img, copyDir, err := c.unpackable(ref)
	if err != nil {
		return err
	}
	err = run(or(c.Umoci, "umoci"), "unpack", "--image", img, bundle)
	if err != nil && copyDir != "" {
		// umoci checks every blob's digest and every layer's diff_id, which sameImage
		// does not. A copy it refuses is removed, so the next start makes it again; this
		// start fails, with no second try.
		if rerr := c.removeCopy(copyDir); rerr != nil {
			return fmt.Errorf("image %s: its gzip copy %s was refused by umoci and could not be removed (%v): %v", ref, copyDir, rerr, err)
		}
		return fmt.Errorf("image %s: its gzip copy %s was refused by umoci and removed; the next start makes it again: %v", ref, copyDir, err)
	}
	return err
}

// removeCopy removes one gzip copy, the folder gzipDir/DIGEST of the cache, following
// no link: gzipDir and the copy's folder must each be a directory, not a link.
func (c Cache) removeCopy(dir string) error {
	parent := filepath.Join(c.Dir, gzipDir)
	if filepath.Dir(dir) != parent {
		return fmt.Errorf("%s is not a folder of %s", dir, parent)
	}
	for _, p := range []string{parent, dir} {
		fi, err := os.Lstat(p)
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil {
			return err
		}
		if !fi.IsDir() {
			return fmt.Errorf("%s is not a directory", p)
		}
	}
	return os.RemoveAll(dir)
}

// gzipDir holds, under the cache, one OCI layout for each image unpacked from a gzip
// copy, named by the original manifest's digest. reset empties it with the rest.
const gzipDir = "gzip"

const gzipLayer = "application/vnd.oci.image.layer.v1.tar+gzip"

// unpackable is the image umoci unpacks for ref, as "layout:name": ref's own image in
// the cache, or, when one of its layers is zstd, a gzip copy of it.
//
// The copy is made once, by skopeo, from the blobs of the image the pull checked, into
// a layout of its own: in the cache's own layout skopeo finds the zstd blobs already
// there, reuses them and converts nothing. The copy is used only when its config is
// the original's, the same blob by digest, and it has as many layers, each gzip. The
// config's diff_ids are the digests of the original's uncompressed layers, and umoci
// refuses a layer whose uncompressed digest is not its diff_id ("diffid mismatch"), so
// what is unpacked is the original's layers, byte for byte. The digest the pull
// returned, and the node reports, stays the original's.
//
// Cost: the copy's layers on disk beside the original's, and one decompression and
// gzip compression of every layer at the first unpack (plans/home-cluster.md, "Build
// log: 4.2", has a figure). Later unpacks use the copy.
//
// copyDir is the copy's folder when the image is a copy, else "".
func (c Cache) unpackable(ref string) (img, copyDir string, err error) {
	own := c.Dir + ":" + tag(ref)
	d := c.Digest(ref)
	if d == "" {
		return "", "", fmt.Errorf("image %s is not in the cache", ref)
	}
	m, err := readManifest(c.Dir, d)
	if err != nil {
		return "", "", err
	}
	if !hasZstd(m) {
		return own, "", nil
	}
	_, hx, _ := strings.Cut(d, ":")
	dir := filepath.Join(c.Dir, gzipDir, hx)
	const name = "gzip"
	if g := layoutDigest(dir, name); g != "" && sameImage(m, dir, g) == nil {
		return dir + ":" + name, dir, nil
	}
	if err := c.removeCopy(dir); err != nil {
		return "", "", err
	}
	if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
		return "", "", err
	}
	if err := run(or(c.Skopeo, "skopeo"), "copy", "--dest-compress-format", "gzip",
		"oci:"+own, "oci:"+dir+":"+name); err != nil {
		return "", "", fmt.Errorf("image %s has zstd layers, which umoci cannot read, and its gzip copy failed: %v", ref, err)
	}
	g := layoutDigest(dir, name)
	if g == "" {
		return "", "", fmt.Errorf("image %s: no manifest in its gzip copy", ref)
	}
	if err := sameImage(m, dir, g); err != nil {
		return "", "", fmt.Errorf("image %s: its gzip copy is refused: %v", ref, err)
	}
	// The copy is on disk before an execution uses it, as a pull is.
	if err := syncfs(dir); err != nil {
		return "", "", err
	}
	return dir + ":" + name, dir, nil
}

// hasZstd is whether a layer of m is compressed with zstd.
func hasZstd(m manifest) bool {
	for _, l := range m.Layers {
		if strings.Contains(l.MediaType, "zstd") {
			return true
		}
	}
	return false
}

// sameImage is whether the manifest with digest g in the layout dir is a gzip copy of
// m: whole, with m's config by digest and as many layers, each gzip.
func sameImage(m manifest, dir, g string) error {
	gm, err := readManifest(dir, g)
	if err != nil {
		return err
	}
	if gm.Config.Digest != m.Config.Digest {
		return fmt.Errorf("its config is %s, not the image's %s", gm.Config.Digest, m.Config.Digest)
	}
	if len(gm.Layers) != len(m.Layers) {
		return fmt.Errorf("it has %d layers, not the image's %d", len(gm.Layers), len(m.Layers))
	}
	for i, l := range gm.Layers {
		if l.MediaType != gzipLayer {
			return fmt.Errorf("its layer %d is %s, not gzip", i, l.MediaType)
		}
	}
	return nil
}

func or(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

// run runs a tool and returns an error carrying the last 2 KB of its output.
func run(name string, args ...string) error {
	var out bytes.Buffer
	cmd := exec.Command(name, args...)
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(out.String())
		if len(msg) > 2048 {
			msg = msg[len(msg)-2048:]
		}
		return fmt.Errorf("%s %s: %v: %s", name, args[0], err, msg)
	}
	return nil
}
