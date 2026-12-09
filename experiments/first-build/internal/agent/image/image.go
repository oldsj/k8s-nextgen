// Package image pulls OCI images with skopeo into one shared OCI layout and
// unpacks them with umoci into a bundle (plans/stage4.md, "Running an
// execution", step 4). Checked against skopeo 1.13.3 and umoci 0.4.7.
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
func (c Cache) Digest(ref string) string {
	b, err := os.ReadFile(filepath.Join(c.Dir, "index.json"))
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
	t := tag(ref)
	for _, m := range idx.Manifests {
		if m.Annotations["org.opencontainers.image.ref.name"] == t {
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
	blob := func(dg string) string {
		alg, hex, _ := strings.Cut(dg, ":")
		return filepath.Join(c.Dir, "blobs", alg, hex)
	}
	b, err := os.ReadFile(blob(d))
	if err != nil {
		return err
	}
	if h := sha256.Sum256(b); "sha256:"+hex.EncodeToString(h[:]) != d {
		return fmt.Errorf("manifest %s does not match its hash", d)
	}
	type desc struct {
		Digest string `json:"digest"`
		Size   int64  `json:"size"`
	}
	var m struct {
		Config desc   `json:"config"`
		Layers []desc `json:"layers"`
	}
	if err := json.Unmarshal(b, &m); err != nil {
		return fmt.Errorf("manifest %s: %v", d, err)
	}
	for _, x := range append([]desc{m.Config}, m.Layers...) {
		fi, err := os.Stat(blob(x.Digest))
		if err != nil {
			return err
		}
		if fi.Size() != x.Size {
			return fmt.Errorf("blob %s is %d bytes, not %d", x.Digest, fi.Size(), x.Size)
		}
	}
	return nil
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
	return run(or(c.Umoci, "umoci"), "unpack", "--image", c.Dir+":"+tag(ref), bundle)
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
