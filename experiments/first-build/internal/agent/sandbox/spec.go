//go:build linux

package sandbox

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/agent/beneath"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// SpecOptions are the changes made to umoci's config.json.
type SpecOptions struct {
	Args     []string // empty: the image's own
	Env      []string // KEY=VALUE, appended
	Hostname string
	NetNS    string // namespace path
	Cgroup   string // linux.cgroupsPath
	Memory   int64
	Hosts    string // /etc/hosts content
	Resolver string // the nameserver for /etc/resolv.conf; empty: none
	// HostsFile, when set, is a host file holding Hosts, bind-mounted read-only at /etc/hosts,
	// so the agent can rewrite it while the sandbox runs (a bind mount is not under the
	// rootfs overlay).
	HostsFile string
	// Binds are host directories passed in read-write: a volume's data directory. They are
	// not under the rootfs overlay, so writes and fsync reach the host filesystem.
	Binds []Bind
	// ReadOnly are host files and directories passed in read-only: an execution's secret
	// files, from the agent's ramfs.
	ReadOnly []Bind
	// SecretEnv are KEY=VALUE pairs that hold secret values. With any, the patched
	// config.json is written to SpecDir, a directory in the agent's ramfs, with an absolute
	// root path, and the bundle's own config.json on disk is left without them. runsc is
	// then given SpecDir as its bundle.
	SecretEnv []string
	SpecDir   string
	// User is the workload's user, nodeproto.Assignment.User: "" keeps the image's own;
	// "UID" or "UID:GID" sets the process's uid and gid, with no additional groups. Either way
	// PatchSpec refuses uid 0 (CheckNotRoot says why first). The capabilities stay umoci's
	// default, three in every set, ambient included, so a user other than root holds them too
	// (plans/home-cluster.md, "Build log: no instance starts as uid 0").
	User string
}

// Bind is one host directory at a path inside the sandbox.
type Bind struct{ Source, Dest string }

// RootError is a start refused because the process would run as uid 0.
type RootError struct{ Msg string }

func (e *RootError) Error() string { return e.Msg }

// CheckNotRoot refuses an execution whose process would run as uid 0 (ADR 0013: "An image
// that must start as root ... does not run. It runs only if it also works as a fixed user set
// by number"). The user is the workload's user field, when set; else the image's own, which umoci
// has written into the bundle's config.json as a number, a name looked up in the image's own
// /etc/passwd. imageUser is the USER line of the image's config, as ImageUser reads it, used
// only in the words. Group 0, primary or additional, is not refused. The error is a
// *RootError whose text names the workload's user field as the fix.
func CheckNotRoot(bundle, user, imageUser string) error {
	uid, _, err := SpecUserAs(bundle, user)
	if err != nil {
		return err
	}
	if uid < 0 || int64(uid) > maxUID {
		return &RootError{Msg: fmt.Sprintf("the process's uid %d is not a uid from 1 to %d; no instance runs as root: set the workload's user to a number other than 0, such as \"user\": \"1000\"", uid, int64(maxUID))}
	}
	if uid != 0 {
		return nil
	}
	const fix = `; no instance runs as root: set the workload's user to a number other than 0, such as "user": "1000", one the image's files allow`
	switch {
	case user != "":
		return &RootError{Msg: fmt.Sprintf("the workload's user %q is uid 0%s", user, fix)}
	case imageUser == "":
		return &RootError{Msg: "the image declares no user, so its process would run as uid 0" + fix}
	default:
		return &RootError{Msg: fmt.Sprintf("the image declares user %q, which is uid 0%s", imageUser, fix)}
	}
}

// maxUID is the largest uid the kernel and runsc take (uid_t is 32 bits; -1 is never a uid).
const maxUID = 1<<32 - 2

// nonRootUID is whether v, a config.json uid as encoding/json or PatchSpec left it, is a whole
// number from 1 to maxUID.
func nonRootUID(v any) bool {
	switch n := v.(type) {
	case int:
		return n >= 1 && int64(n) <= maxUID
	case float64:
		return n >= 1 && n <= maxUID && n == float64(int64(n))
	}
	return false
}

// ImageUser is the User of the image's config, read from the OCI layout in cacheDir by the
// manifest digest the pull returned: "" when the image declares none, or when the layout
// cannot be read (it only colours CheckNotRoot's words).
func ImageUser(cacheDir, manifestDigest string) string {
	blob := func(d string) []byte {
		alg, hx, ok := strings.Cut(d, ":")
		if !ok || alg != "sha256" || len(hx) != 64 || strings.Trim(hx, "0123456789abcdef") != "" {
			return nil
		}
		b, _ := os.ReadFile(filepath.Join(cacheDir, "blobs", "sha256", hx))
		return b
	}
	var m struct {
		Config struct {
			Digest string `json:"digest"`
		} `json:"config"`
	}
	if json.Unmarshal(blob(manifestDigest), &m) != nil {
		return ""
	}
	var c struct {
		Config struct {
			User string `json:"User"`
		} `json:"config"`
	}
	if json.Unmarshal(blob(m.Config.Digest), &c) != nil {
		return ""
	}
	return c.Config.User
}

// PatchSpec patches bundle/config.json and writes /etc/hosts and /etc/resolv.conf into the
// rootfs; resolv.conf names the agent's resolver, or is empty. Files are written before the sandbox
// starts: with runsc's default rootfs overlay (root:self), a file the host
// writes into the rootfs later is not seen inside.
func PatchSpec(bundle string, o SpecOptions) error {
	p := filepath.Join(bundle, "config.json")
	b, err := os.ReadFile(p)
	if err != nil {
		return err
	}
	var cfg map[string]any
	if err := json.Unmarshal(b, &cfg); err != nil {
		return err
	}
	proc, _ := cfg["process"].(map[string]any)
	if proc == nil {
		return errors.New("config.json has no process")
	}
	proc["terminal"] = false // with a terminal runsc prints nothing to the log
	if uid, gid, ok := nodeproto.ParseUser(o.User); ok {
		proc["user"] = map[string]any{"uid": uid, "gid": gid}
	} else if o.User != "" {
		return fmt.Errorf("user %q is not UID or UID:GID", o.User)
	}
	// No spec leaves here with uid 0 (ADR 0013), whatever the caller checked before: the
	// workload's user, or the image's as umoci wrote it. The uid is compared as a number, and
	// one that runsc could read as 0 (-0, 0.0, 2^32 and above) is refused too.
	if u, _ := proc["user"].(map[string]any); u == nil || !nonRootUID(u["uid"]) {
		return &RootError{Msg: "no instance runs as root: the process's user is uid 0, unset, or not a uid from 1 to 4294967294 in config.json"}
	}
	if len(o.Args) > 0 {
		proc["args"] = o.Args
	}
	env, _ := proc["env"].([]any)
	for _, e := range o.Env {
		env = append(env, e)
	}
	proc["env"] = env
	if o.Hostname != "" {
		cfg["hostname"] = o.Hostname
	}
	lx, _ := cfg["linux"].(map[string]any)
	if lx == nil {
		lx = map[string]any{}
		cfg["linux"] = lx
	}
	nss, _ := lx["namespaces"].([]any)
	found := false
	for _, n := range nss {
		if m, ok := n.(map[string]any); ok && m["type"] == "network" {
			m["path"] = o.NetNS
			found = true
		}
	}
	if !found {
		nss = append(nss, map[string]any{"type": "network", "path": o.NetNS})
	}
	lx["namespaces"] = nss
	lx["cgroupsPath"] = o.Cgroup
	res, _ := lx["resources"].(map[string]any)
	if res == nil {
		res = map[string]any{}
		lx["resources"] = res
	}
	// The cgroup enforces the limit; the spec makes it show inside
	// (/proc/meminfo). swap equal to limit means no swap in OCI.
	res["memory"] = map[string]any{"limit": o.Memory, "swap": o.Memory}
	ensureShm(cfg)
	if o.HostsFile != "" {
		if err := WriteHosts(o.HostsFile, o.Hosts); err != nil {
			return err
		}
		mounts, _ := cfg["mounts"].([]any)
		cfg["mounts"] = append(mounts, map[string]any{"destination": "/etc/hosts", "type": "bind",
			"source": o.HostsFile, "options": []string{"rbind", "ro"}})
	}

	for _, b := range o.Binds {
		mounts, _ := cfg["mounts"].([]any)
		cfg["mounts"] = append(mounts, map[string]any{"destination": b.Dest, "type": "bind",
			"source": b.Source, "options": []string{"rbind", "rw"}})
	}

	for _, b := range o.ReadOnly {
		mounts, _ := cfg["mounts"].([]any)
		cfg["mounts"] = append(mounts, map[string]any{"destination": b.Dest, "type": "bind",
			"source": b.Source, "options": []string{"rbind", "ro"}})
	}

	// The rootfs is the image's, and the agent is root: an image's etc, hosts or resolv.conf
	// may be a symlink that points out of the rootfs. Each write is resolved beneath the
	// rootfs by the kernel, as the sandbox itself would resolve it, and what is at the name
	// is replaced, never followed.
	rootfs, err := beneath.Open(filepath.Join(bundle, "rootfs"))
	if err != nil {
		return err
	}
	defer rootfs.Close()
	resolv := ""
	if o.Resolver != "" {
		resolv = "nameserver " + o.Resolver + "\n"
	}
	for _, f := range []struct{ name, content string }{{"etc/hosts", o.Hosts}, {"etc/resolv.conf", resolv}} {
		if err := rootfs.WriteFile(f.name, []byte(f.content), 0o644); err != nil {
			return fmt.Errorf("the image's /etc: %v", err)
		}
	}
	out, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(p, out, 0o644); err != nil {
		return err
	}
	if len(o.SecretEnv) == 0 {
		return nil
	}
	// The spec that holds secret values goes to the ramfs only.
	if !strings.HasPrefix(o.SpecDir, SecretsRoot+"/") || mountType(SecretsRoot) != "ramfs" {
		return errors.New("a secret in the environment needs the agent's ramfs for its config.json; none is written")
	}
	for _, e := range o.SecretEnv {
		env = append(env, e)
	}
	proc["env"] = env
	root, _ := cfg["root"].(map[string]any)
	if root == nil {
		root = map[string]any{}
		cfg["root"] = root
	}
	// Always the bundle's own rootfs, whatever the spec said.
	root["path"] = filepath.Join(bundle, "rootfs")
	out, err = json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(o.SpecDir, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(o.SpecDir, "config.json"), out, 0o600)
}

// ensureShm adds a /dev/shm tmpfs when umoci's spec has none (0.4.7 has one).
func ensureShm(cfg map[string]any) {
	mounts, _ := cfg["mounts"].([]any)
	for _, m := range mounts {
		if mm, ok := m.(map[string]any); ok && mm["destination"] == "/dev/shm" {
			return
		}
	}
	cfg["mounts"] = append(mounts, map[string]any{
		"destination": "/dev/shm", "type": "tmpfs", "source": "shm",
		"options": []string{"nosuid", "noexec", "nodev", "mode=1777", "size=65536k"},
	})
}

// WriteHosts rewrites a hosts file in place, keeping its inode, so a bind mount of it sees the
// new content.
func WriteHosts(path, content string) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := f.WriteString(content); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}
