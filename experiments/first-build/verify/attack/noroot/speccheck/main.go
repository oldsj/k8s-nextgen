//go:build linux

// Command speccheck drives sandbox.CheckNotRoot and sandbox.PatchSpec with crafted bundles,
// for verify/attack/noroot.sh: config.json user forms umoci never writes (uid absent, a string,
// -0, 0.0, 2^32) and workload user strings (leading zeros, signs, spaces, hex, wrap). It prints
// one line per case: what CheckNotRoot said, what PatchSpec said, and the uid left in the spec.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
)

func short(err error) string {
	if err == nil {
		return "ok"
	}
	s := err.Error()
	if len(s) > 90 {
		s = s[:90] + "..."
	}
	return s
}

func one(work, name, userJSON, wlUser string) {
	b := filepath.Join(work, name)
	os.MkdirAll(filepath.Join(b, "rootfs", "etc"), 0o755)
	proc := `{"args":["sh"],"cwd":"/"` + userJSON + `}`
	os.WriteFile(filepath.Join(b, "config.json"), []byte(`{"ociVersion":"1.0.0","process":`+proc+`,"root":{"path":"rootfs"},"linux":{}}`), 0o644)
	c := sandbox.CheckNotRoot(b, wlUser, "")
	p := sandbox.PatchSpec(b, sandbox.SpecOptions{User: wlUser, NetNS: "/nonexistent", Cgroup: "x", Memory: 1 << 20})
	var cfg struct {
		Process struct {
			User json.RawMessage `json:"user"`
		} `json:"process"`
	}
	raw, _ := os.ReadFile(filepath.Join(b, "config.json"))
	json.Unmarshal(raw, &cfg)
	left := "(unchanged)"
	if p == nil {
		left = string(cfg.Process.User)
	}
	fmt.Printf("SPEC %-14s user field %-14q CheckNotRoot: %s | PatchSpec: %s | spec user after: %s\n", name, wlUser, short(c), short(p), left)
}

func main() {
	work := os.Args[1]
	// The image's user as config.json holds it, workload user empty.
	one(work, "uid-absent", `,"user":{"gid":0}`, "")
	one(work, "user-absent", ``, "")
	one(work, "uid-string0", `,"user":{"uid":"0","gid":0}`, "")
	one(work, "uid-neg0", `,"user":{"uid":-0.0,"gid":0}`, "")
	one(work, "uid-0.0", `,"user":{"uid":0.0,"gid":0}`, "")
	one(work, "uid-2^32", `,"user":{"uid":4294967296,"gid":0}`, "")
	one(work, "uid-1000", `,"user":{"uid":1000,"gid":0}`, "")
	// Workload user strings over an image whose uid is 1000.
	for _, u := range []string{"0", "00", "0000000000", "00000000000", "+0", "-0", " 0", "0 ", "0x0", "4294967296", "2147483648", "toor", "0:1000", "1000:0", "1000"} {
		one(work, "wl", `,"user":{"uid":1000,"gid":1000}`, u)
	}
}
