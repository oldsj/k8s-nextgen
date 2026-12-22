// Package image pulls OCI images with skopeo into one shared OCI layout and
// unpacks them with umoci into a bundle (plans/stage4.md, "Running an
// execution", step 4). Checked against skopeo 1.13.3 and umoci 0.4.7.
//
// umoci 0.4.7 reads gzip and uncompressed layers only. An image with a zstd
// layer is pulled as it is, so the layout holds the manifest the registry
// served under the digest skopeo checked, and it is unpacked from a copy made
// on the node with the same config and its layers in gzip (plans/home-cluster.md,
// "Build log: 4.2").
//
// The image unpacked is the image the pull returned, by digest (plans/home-cluster.md,
// "Build log: the unpack is bound to the pulled digest"). The pull returns a manifest
// digest and agrees it with the digest the reference declares. The unpack takes that
// digest, refuses when the cache's name for the reference no longer holds it, makes a
// layout of that one manifest for umoci, and hashes the manifest, its config and each
// layer there before umoci reads any of them.
//
// A cache an agent before that check filled (release 8) holds, under a reference to an index by
// digest, the manifest skopeo chose, and no index. The cache cannot vouch for that manifest, so a
// start takes it as a miss and pulls the reference again, with every check a first pull makes
// (plans/home-cluster.md, "Build log: a cache that cannot vouch is a miss").
package image

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
)

// Refused is a start the cache refuses: what it holds is not the image the start names. It
// is not a failed pull, and nothing is unpacked.
type Refused struct{ Msg string }

func (e *Refused) Error() string { return e.Msg }

func refuse(format string, a ...any) error { return &Refused{Msg: fmt.Sprintf(format, a...)} }

// unvouched is a manifest the cache holds under a reference by digest that is not the declared
// digest, with no blob of the declared digest in the cache to vouch for it: what an agent before
// the declared digest was checked left behind for a reference to an index. Pull takes it as a
// miss and pulls again; UnpackDigest, after a pull, refuses it.
type unvouched struct{ ref, held, declared string }

func (u *unvouched) Error() string {
	return fmt.Sprintf("the node's image cache holds manifest %s under %s, not the declared %s, and no index %s that lists it", u.held, u.ref, u.declared, u.declared)
}

// declared is the digest ref names after its "@", or "" for a reference by tag.
func declared(ref string) string {
	_, d, ok := strings.Cut(ref, "@")
	if !ok {
		return ""
	}
	return d
}

// Cache is an OCI layout shared across runs and executions.
type Cache struct {
	Dir    string
	Skopeo string // "" is "skopeo"
	Umoci  string // "" is "umoci"
	// Logf takes one event line, such as a pull made again because the cache could not vouch
	// for what it held. nil writes the line to standard error, which is the agent's output.
	Logf func(format string, args ...any)
}

func (c Cache) logf(format string, args ...any) {
	if c.Logf != nil {
		c.Logf(format, args...)
		return
	}
	fmt.Fprintf(os.Stderr, format+"\n", args...)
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
//
// What the cache holds under ref's name is taken without a pull only when it is the digest ref
// declares, or a manifest the declared index, kept in the cache whole, lists. When the cache holds
// another manifest and no blob of the declared digest (unvouched), that is a miss, not a refusal:
// ref is pulled again as if never seen, the index read from the registry and hashed against the
// declared digest before it is kept, the manifest skopeo writes checked against that index. A
// different image cannot come in through the miss: what the registry serves must hash to the
// declared digest, or nothing is kept. When the pull fails, the error says both, and the cache is
// as it was, so the next start tries again. Anything else the cache contradicts is refused.
func (c Cache) Pull(ref string) (digest string, cached bool, err error) {
	unlock, err := c.lock()
	if err != nil {
		return "", false, err
	}
	defer unlock()
	var miss *unvouched
	if d := c.Digest(ref); d != "" && c.check(d) == nil {
		// The pull is skipped. What the cache holds under ref's name is taken only when it is
		// the digest ref declares, or a manifest of the declared index kept in the cache.
		err := c.agrees(ref, d)
		if err == nil {
			return d, true, nil
		}
		if !errors.As(err, &miss) {
			return "", true, err
		}
	}
	d, err := c.pull(ref, miss)
	if err != nil {
		if miss != nil {
			return "", false, fmt.Errorf("%v, so the cache cannot vouch for it; it was pulled again, and the pull failed: %w", miss, err)
		}
		return "", false, err
	}
	if miss != nil {
		got := fmt.Sprintf("the registry served index %s, which lists manifest %s for linux/%s, and the cache now holds both", miss.declared, d, runtime.GOARCH)
		if d == miss.declared {
			got = fmt.Sprintf("the registry served the declared manifest %s itself, and the cache now holds it under the reference", d)
		}
		c.logf("image %s: %v, so the cache could not vouch for it; pulled it again: %s", ref, miss, got)
	}
	return d, false, nil
}

// pull copies ref into the layout, under the cache's lock, and returns the manifest digest it
// wrote, checked. miss is the manifest the cache could not vouch for, or nil.
func (c Cache) pull(ref string, miss *unvouched) (string, error) {
	// skopeo does not sync what it writes. After a power cut the layout can hold empty
	// or short files: index.json, oci-layout or blobs. When the layout does not parse,
	// or ref's image in it is short, start the cache again. Its images are pulled again.
	// A miss is a whole manifest the cache cannot vouch for: the cache is kept, and skopeo
	// writes the pulled manifest under ref's name in its place.
	if miss == nil && (c.damaged() || c.Digest(ref) != "") {
		if err := c.reset(); err != nil {
			return "", err
		}
	}
	// A reference by digest may name an index. skopeo then writes the manifest it chooses
	// from it for this machine, under another digest. So the index is kept in the cache first,
	// by its digest, and a later start, which skips the pull, checks the two against it.
	kept := false
	if a := declared(ref); a != "" {
		var err error
		if kept, err = c.keepIndex(ref, a); err != nil {
			return "", err
		}
	}
	d, err := c.copyIn(ref)
	if err != nil && miss != nil && kept {
		// The index kept for a miss was not in the cache before it: it goes, so the next start
		// meets the same miss and pulls again.
		os.Remove(blobPath(c.Dir, miss.declared))
	}
	return d, err
}

// copyIn runs skopeo for ref and checks what it wrote under ref's name.
//
// A reference by digest is copied with --preserve-digests: skopeo writes the manifest the
// registry served, byte for byte, under the digest the declared index or list names for this
// machine. Without it skopeo turns a Docker image manifest, which a Docker manifest list names,
// into an OCI manifest of its own, with its config written again, so the manifest under the
// name was one no list names and the start was refused (plans/home-in-shadow.d/img1.md). A
// manifest skopeo cannot keep as served fails the pull, and nothing is kept under the name. A
// reference by tag is copied as before.
func (c Cache) copyIn(ref string) (string, error) {
	args := []string{"copy", "--retry-times", "2"}
	if declared(ref) != "" {
		args = append(args, "--preserve-digests")
	}
	if err := run(or(c.Skopeo, "skopeo"), append(args, "docker://"+Qualify(ref), "oci:"+c.Dir+":"+tag(ref))...); err != nil {
		return "", err
	}
	d := c.Digest(ref)
	if d == "" {
		return "", fmt.Errorf("skopeo copy %s: no manifest in the layout afterwards", ref)
	}
	if err := c.check(d); err != nil {
		return "", fmt.Errorf("skopeo copy %s: %v", ref, err)
	}
	if err := c.vouched(ref, d); err != nil {
		return "", err
	}
	// The pull is on disk before any execution uses it.
	if err := syncfs(c.Dir); err != nil {
		return "", err
	}
	return d, nil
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
	MediaType string       `json:"mediaType"`
	Config    descriptor   `json:"config"`
	Layers    []descriptor `json:"layers"`
}

// sum is the digest of b.
func sum(b []byte) string {
	h := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(h[:])
}

// validDigest is whether d is "sha256:" and 64 lowercase hex digits, so a blob path made
// from it stays inside the layout.
func validDigest(d string) bool {
	alg, hx, ok := strings.Cut(d, ":")
	return ok && alg == "sha256" && len(hx) == 64 && strings.Trim(hx, "0123456789abcdef") == ""
}

// hashFile is the digest and size of the file at p, read whole.
func hashFile(p string) (string, int64, error) {
	f, err := os.Open(p)
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", n, err
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil)), n, nil
}

// verify reads the manifest with digest d from the layout in dir and hashes it, its config
// and each of its layers against their digests and sizes. A blob that does not hash to its
// digest is refused (*Refused), with both digests. It returns the bytes it read.
func verify(dir, d string) (manifest, int64, error) {
	m, err := readManifest(dir, d)
	if err != nil {
		return m, 0, err
	}
	var n int64
	for i, x := range append([]descriptor{m.Config}, m.Layers...) {
		if !validDigest(x.Digest) {
			return m, n, refuse("manifest %s names blob %q, which is not sha256 and 64 hex digits; nothing was unpacked", d, x.Digest)
		}
		got, size, err := hashFile(blobPath(dir, x.Digest))
		if err != nil {
			return m, n, err
		}
		n += size
		if got != x.Digest || size != x.Size {
			what := "its config"
			if i > 0 {
				what = fmt.Sprintf("its layer %d", i)
			}
			return m, n, refuse("blob %s, %s of manifest %s, hashes to %s (%d bytes) in the node's image cache, not %s (%d bytes); nothing was unpacked", x.Digest, what, d, got, size, x.Digest, x.Size)
		}
	}
	return m, n, nil
}

// agrees is whether d, the manifest the cache holds under ref's name, is the image ref names:
// any manifest for a reference by tag; for a reference by digest, that digest, or a manifest
// for this machine that the index with that digest lists, the index kept in the cache whole.
// With no blob of the declared digest in the cache, it is *unvouched; any other disagreement
// is refused (*Refused).
func (c Cache) agrees(ref, d string) error {
	a := declared(ref)
	if a == "" || a == d {
		return nil
	}
	if !validDigest(a) {
		return refuse("image %s declares digest %q, which is not sha256 and 64 hex digits; nothing was unpacked", ref, a)
	}
	const why = "the cache was changed after the pull, or by something other than the node agent; nothing was unpacked"
	b, err := os.ReadFile(blobPath(c.Dir, a))
	if errors.Is(err, os.ErrNotExist) {
		return &unvouched{ref: ref, held: d, declared: a}
	}
	if err != nil {
		return refuse("the node's image cache holds manifest %s under %s, not the declared %s, and the index %s cannot be read (%v); %s", d, ref, a, a, err, why)
	}
	if err := indexLists(b, a, d); err != nil {
		return refuse("the node's image cache holds manifest %s under %s, not the declared %s (%v); %s", d, ref, a, err, why)
	}
	return nil
}

// vouched is agrees after a pull, when there is no miss to take: a manifest the cache cannot
// vouch for is refused, with agrees' words.
func (c Cache) vouched(ref, d string) error {
	err := c.agrees(ref, d)
	var u *unvouched
	if errors.As(err, &u) {
		return refuse("%v; the cache was changed after the pull, or by something other than the node agent; nothing was unpacked", u)
	}
	return err
}

// indexLists is whether b, kept as digest a, is an index that lists manifest d for linux on
// this machine's architecture.
func indexLists(b []byte, a, d string) error {
	if got := sum(b); got != a {
		return fmt.Errorf("the index kept as %s hashes to %s", a, got)
	}
	var idx struct {
		MediaType string `json:"mediaType"`
		Manifests []struct {
			Digest   string `json:"digest"`
			Platform struct {
				OS           string `json:"os"`
				Architecture string `json:"architecture"`
			} `json:"platform"`
		} `json:"manifests"`
	}
	if json.Unmarshal(b, &idx) != nil || len(idx.Manifests) == 0 {
		return fmt.Errorf("%s is not an index", a)
	}
	// An OCI index (its media type may be left out) or a Docker manifest list: both list
	// manifests by digest and platform, in the same fields.
	switch idx.MediaType {
	case "", ociIndex, dockerList:
	default:
		return fmt.Errorf("%s is of media type %q, which is neither an OCI index nor a Docker manifest list", a, idx.MediaType)
	}
	for _, m := range idx.Manifests {
		if m.Digest == d && m.Platform.OS == "linux" && m.Platform.Architecture == runtime.GOARCH {
			return nil
		}
	}
	return fmt.Errorf("the index %s does not list %s for linux/%s", a, d, runtime.GOARCH)
}

// keepIndex reads what the registry serves for ref, declared as digest a, checks that it
// hashes to a, and keeps it in the cache as blob a when it is an index. Cost: one more request
// to the registry at the first pull of every reference by digest. kept is whether it kept an
// index.
func (c Cache) keepIndex(ref, a string) (kept bool, err error) {
	if !validDigest(a) {
		return false, fmt.Errorf("image %s declares digest %q, which is not sha256 and 64 hex digits", ref, a)
	}
	var out, errb bytes.Buffer
	cmd := exec.Command(or(c.Skopeo, "skopeo"), "inspect", "--raw", "docker://"+Qualify(ref))
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		return false, fmt.Errorf("skopeo inspect %s: %v: %s", ref, err, strings.TrimSpace(errb.String()))
	}
	if got := sum(out.Bytes()); got != a {
		return false, fmt.Errorf("image %s: the registry served %s, not the declared %s", ref, got, a)
	}
	var idx struct {
		Manifests []json.RawMessage `json:"manifests"`
	}
	if json.Unmarshal(out.Bytes(), &idx) != nil || len(idx.Manifests) == 0 {
		return false, nil // a manifest: skopeo writes it under a itself
	}
	if err := os.MkdirAll(filepath.Join(c.Dir, "blobs", "sha256"), 0o755); err != nil {
		return false, err
	}
	p := blobPath(c.Dir, a)
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, out.Bytes(), 0o644); err != nil {
		return false, err
	}
	if err := os.Rename(tmp, p); err != nil {
		return false, err
	}
	return true, nil
}

func blobPath(dir, dg string) string {
	alg, hex, _ := strings.Cut(dg, ":")
	return filepath.Join(dir, "blobs", alg, hex)
}

// readManifest reads the manifest with digest d from the layout in dir and checks that
// it and every blob it names are whole, as check does.
func readManifest(dir, d string) (manifest, error) {
	var m manifest
	if !validDigest(d) {
		return m, fmt.Errorf("manifest %q is not sha256 and 64 hex digits", d)
	}
	b, err := os.ReadFile(blobPath(dir, d))
	if err != nil {
		return m, err
	}
	if got := sum(b); got != d {
		return m, refuse("manifest %s hashes to %s in the node's image cache; nothing was unpacked", d, got)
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

// Unpack unpacks what the cache holds for ref now. It is for `nextgen agent try`, which
// pulls and unpacks in one breath; the agent uses UnpackDigest with the digest Pull returned.
func (c Cache) Unpack(ref, bundle string) error {
	d := c.Digest(ref)
	if d == "" {
		return fmt.Errorf("image %s is not in the cache", ref)
	}
	return c.UnpackDigest(ref, d, bundle)
}

// viewDir holds, under the cache, the layout made for one unpack: one manifest, named
// "image", with its blobs linked from the layout they are in. umoci reads that layout and no
// other. It is removed after the unpack, and reset empties it with the rest.
const viewDir = "unpack"

// view makes the layout of manifest d, from the layout src, for one unpack, and returns its
// folder. Its blobs are hard links, so it costs no copy.
func (c Cache) view(src, d string, m manifest) (string, error) {
	_, hx, _ := strings.Cut(d, ":")
	dir := filepath.Join(c.Dir, viewDir, hx)
	if err := os.RemoveAll(dir); err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Join(dir, "blobs", "sha256"), 0o755); err != nil {
		return "", err
	}
	for _, x := range append([]descriptor{{Digest: d}, m.Config}, m.Layers...) {
		if !validDigest(x.Digest) {
			return "", refuse("manifest %s names blob %q, which is not sha256 and 64 hex digits; nothing was unpacked", d, x.Digest)
		}
		if err := os.Link(blobPath(src, x.Digest), blobPath(dir, x.Digest)); err != nil && !os.IsExist(err) {
			return "", err
		}
	}
	fi, err := os.Stat(blobPath(dir, d))
	if err != nil {
		return "", err
	}
	top, size := d, fi.Size()
	switch m.MediaType {
	case "", ociManifest:
	case dockerManifest:
		// umoci 0.4.7 unpacks OCI manifests only. A Docker image manifest is given to it as
		// an OCI manifest made here, in this layout alone, that names the same config and
		// layers by digest and size, so umoci reads the very blobs d names and verify hashed.
		o, err := ociOf(d, m)
		if err != nil {
			return "", err
		}
		top, size = sum(o), int64(len(o))
		if err := os.WriteFile(blobPath(dir, top), o, 0o644); err != nil {
			return "", err
		}
	default:
		return "", refuse("manifest %s is of media type %q, which the node does not unpack; nothing was unpacked", d, m.MediaType)
	}
	idx, err := json.Marshal(map[string]any{"schemaVersion": 2, "manifests": []any{map[string]any{
		"mediaType": ociManifest, "digest": top, "size": size,
		"annotations": map[string]string{"org.opencontainers.image.ref.name": "image"}}}})
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "oci-layout"), []byte(`{"imageLayoutVersion":"1.0.0"}`), 0o644); err != nil {
		return "", err
	}
	return dir, os.WriteFile(filepath.Join(dir, "index.json"), idx, 0o644)
}

const (
	ociIndex       = "application/vnd.oci.image.index.v1+json"
	ociManifest    = "application/vnd.oci.image.manifest.v1+json"
	dockerList     = "application/vnd.docker.distribution.manifest.list.v2+json"
	dockerManifest = "application/vnd.docker.distribution.manifest.v2+json"
)

// The Docker config and layer media types a Docker image manifest is unpacked with, and the
// OCI media types umoci reads them as. Any other is refused.
const (
	dockerConfig = "application/vnd.docker.container.image.v1+json"
	dockerLayer  = "application/vnd.docker.image.rootfs.diff.tar.gzip"
	ociConfig    = "application/vnd.oci.image.config.v1+json"
)

// ociOf is an OCI manifest naming what the Docker image manifest d (m) names: the same config
// and layers, by digest and size, in order, each with its OCI media type. A Docker config is
// JSON in the OCI config's fields, so umoci reads the config d names, byte for byte.
func ociOf(d string, m manifest) ([]byte, error) {
	var xs []descriptor
	for i, x := range append([]descriptor{m.Config}, m.Layers...) {
		want, mt := dockerLayer, gzipLayer
		if i == 0 {
			want, mt = dockerConfig, ociConfig
		}
		if x.MediaType != want {
			what := "its config"
			if i > 0 {
				what = fmt.Sprintf("its layer %d", i)
			}
			return nil, refuse("manifest %s names %s of media type %q, which the node does not unpack; nothing was unpacked", d, what, x.MediaType)
		}
		xs = append(xs, descriptor{MediaType: mt, Digest: x.Digest, Size: x.Size})
	}
	return json.Marshal(map[string]any{"schemaVersion": 2, "mediaType": ociManifest, "config": xs[0], "layers": xs[1:]})
}

// UnpackDigest unpacks manifest d, the digest Pull returned for ref, into a fresh bundle
// directory, and nothing else. It refuses (*Refused), unpacking nothing, when the cache's
// name for ref no longer holds d, or when d's manifest, its config or one of its layers does
// not hash to its digest. umoci reads a layout made for this unpack that holds d alone,
// after every blob of it was hashed there; for an image with a zstd layer, the gzip copy's
// blobs are hashed too, and its layout holds the copy alone.
//
// umoci 0.4.7 checks the digest of each blob it reads as well, a layer's at the layer's end
// (plans/home-cluster.md, "Build log: the unpack is bound to the pulled digest"). The check
// here comes before anything is written, names both digests, and covers the zstd blobs the
// copy is made from, which umoci never reads.
//
// Cost: every blob of the image read and hashed at every start, under the cache's lock.
func (c Cache) UnpackDigest(ref, d, bundle string) error {
	unlock, err := c.lock()
	if err != nil {
		return err
	}
	defer unlock()
	os.RemoveAll(bundle)
	if !validDigest(d) {
		return refuse("image %s: manifest %q is not sha256 and 64 hex digits; nothing was unpacked", ref, d)
	}
	if now := c.Digest(ref); now != d {
		return refuse("image %s: the node's image cache now holds manifest %s under it, not %s, the manifest the pull returned for this start; the cache changed between the pull and the unpack; nothing was unpacked", ref, or(now, "none"), d)
	}
	if err := c.vouched(ref, d); err != nil {
		return err
	}
	defer os.RemoveAll(filepath.Join(c.Dir, viewDir))
	m, err := readManifest(c.Dir, d)
	if err != nil {
		return err
	}
	v, err := c.view(c.Dir, d, m)
	if err != nil {
		return err
	}
	if _, _, err := verify(v, d); err != nil {
		return err
	}
	img, copyDir := v+":image", ""
	if hasZstd(m) {
		cp, g, err := c.gzipCopy(ref, d, m, v)
		if err != nil {
			return err
		}
		gm, err := readManifest(cp, g)
		if err != nil {
			return err
		}
		v2, err := c.view(cp, g, gm)
		if err != nil {
			return err
		}
		img, copyDir = v2+":image", cp
	}
	err = run(or(c.Umoci, "umoci"), "unpack", "--image", img, bundle)
	if err != nil && copyDir != "" {
		// umoci checks every layer's diff_id, which sameImage and verify do not. A copy
		// it refuses is removed, so the next start makes it again; this start fails, with
		// no second try.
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

// gzipCopy is the gzip copy of manifest d (m), whose layers include zstd, as its folder
// and its manifest's digest. v is the layout made for this unpack, which holds d alone and
// whose blobs were hashed.
//
// The copy is made once, by skopeo, from v, into a layout of its own: in the cache's own
// layout skopeo finds the zstd blobs already there, reuses them and converts nothing. The
// copy is used only when its config is the original's, the same blob by digest, it has as
// many layers, each gzip, and every blob of it hashes to its digest; a copy that is not is
// removed and made again. The config's diff_ids are the digests of the original's
// uncompressed layers, and umoci refuses a layer whose uncompressed digest is not its
// diff_id ("diffid mismatch"), so what is unpacked is the original's layers, byte for byte.
// The digest the pull returned, and the node reports, stays the original's.
//
// Cost: the copy's layers on disk beside the original's, and one decompression and gzip
// compression of every layer at the first unpack (plans/home-cluster.md, "Build log: 4.2",
// has a figure). Later unpacks use the copy, and hash its blobs.
func (c Cache) gzipCopy(ref, d string, m manifest, v string) (dir, g string, err error) {
	_, hx, _ := strings.Cut(d, ":")
	dir = filepath.Join(c.Dir, gzipDir, hx)
	const name = "gzip"
	if g := layoutDigest(dir, name); g != "" && sameImage(m, dir, g) == nil {
		if _, _, err := verify(dir, g); err == nil {
			return dir, g, nil
		}
	}
	if err := c.removeCopy(dir); err != nil {
		return "", "", err
	}
	if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
		return "", "", err
	}
	if err := run(or(c.Skopeo, "skopeo"), "copy", "--dest-compress-format", "gzip",
		"oci:"+v+":image", "oci:"+dir+":"+name); err != nil {
		return "", "", fmt.Errorf("image %s has zstd layers, which umoci cannot read, and its gzip copy failed: %v", ref, err)
	}
	g = layoutDigest(dir, name)
	if g == "" {
		return "", "", fmt.Errorf("image %s: no manifest in its gzip copy", ref)
	}
	if err := sameImage(m, dir, g); err != nil {
		return "", "", fmt.Errorf("image %s: its gzip copy is refused: %v", ref, err)
	}
	if _, _, err := verify(dir, g); err != nil {
		return "", "", fmt.Errorf("image %s: its gzip copy is refused: %v", ref, err)
	}
	// The copy is on disk before an execution uses it, as a pull is.
	if err := syncfs(dir); err != nil {
		return "", "", err
	}
	return dir, g, nil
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
