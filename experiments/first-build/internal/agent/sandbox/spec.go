//go:build linux

package sandbox

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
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
	// HostsFile, when set, is a host file holding Hosts, bind-mounted read-only at /etc/hosts,
	// so the agent can rewrite it while the sandbox runs (a bind mount is not under the
	// rootfs overlay).
	HostsFile string
	// Binds are host directories passed in read-write: a volume's data directory. They are
	// not under the rootfs overlay, so writes and fsync reach the host filesystem.
	Binds []Bind
}

// Bind is one host directory at a path inside the sandbox.
type Bind struct{ Source, Dest string }

// PatchSpec patches bundle/config.json and writes /etc/hosts and an empty
// /etc/resolv.conf into the rootfs. Files are written before the sandbox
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

	etc := filepath.Join(bundle, "rootfs", "etc")
	if err := os.MkdirAll(etc, 0o755); err != nil {
		return err
	}
	// An image's /etc/hosts may be a symlink out of the rootfs: replace it.
	for name, content := range map[string]string{"hosts": o.Hosts, "resolv.conf": ""} {
		f := filepath.Join(etc, name)
		os.Remove(f)
		if err := os.WriteFile(f, []byte(content), 0o644); err != nil {
			return err
		}
	}
	out, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(p, out, 0o644)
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
