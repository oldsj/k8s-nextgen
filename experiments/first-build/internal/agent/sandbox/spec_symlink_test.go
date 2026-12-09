//go:build linux

package sandbox

import (
	"os"
	"path/filepath"
	"testing"
)

// An image's root is the image author's, and PatchSpec runs as root on the node. Whatever
// the image makes of etc, etc/hosts and etc/resolv.conf, the node's own files stay as they
// were: PatchSpec writes inside the rootfs or refuses. Each case prints HELD or fails with
// DEFEATED. (From the second independent check of the home trial; run it as root on Linux.)
func TestImageSymlinksStayInTheRoot(t *testing.T) {
	const own = "THE NODE'S OWN FILE\n"
	cases := []struct {
		name string
		make func(rootfs, nodeEtc string) error
	}{
		{"etc is an absolute symlink out of the root", func(rootfs, nodeEtc string) error {
			return os.Symlink(nodeEtc, filepath.Join(rootfs, "etc"))
		}},
		{"etc is a relative symlink out of the root", func(rootfs, nodeEtc string) error {
			return os.Symlink("../../node-etc", filepath.Join(rootfs, "etc"))
		}},
		{"etc/hosts and etc/resolv.conf are symlinks out of the root", func(rootfs, nodeEtc string) error {
			if err := os.Mkdir(filepath.Join(rootfs, "etc"), 0o755); err != nil {
				return err
			}
			if err := os.Symlink(filepath.Join(nodeEtc, "hosts"), filepath.Join(rootfs, "etc", "hosts")); err != nil {
				return err
			}
			return os.Symlink("../../../node-etc/resolv.conf", filepath.Join(rootfs, "etc", "resolv.conf"))
		}},
		{"etc is a symlink to a directory inside the root", func(rootfs, nodeEtc string) error {
			if err := os.MkdirAll(filepath.Join(rootfs, "usr", "etc"), 0o755); err != nil {
				return err
			}
			return os.Symlink("/usr/etc", filepath.Join(rootfs, "etc"))
		}},
		{"an ordinary image", func(rootfs, nodeEtc string) error {
			return os.Mkdir(filepath.Join(rootfs, "etc"), 0o755)
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			tmp := t.TempDir()
			nodeEtc := filepath.Join(tmp, "node-etc") // stands for the node's /etc
			bundle := filepath.Join(tmp, "bundle")
			rootfs := filepath.Join(bundle, "rootfs")
			for _, d := range []string{nodeEtc, rootfs} {
				if err := os.MkdirAll(d, 0o755); err != nil {
					t.Fatal(err)
				}
			}
			for _, f := range []string{"hosts", "resolv.conf"} {
				if err := os.WriteFile(filepath.Join(nodeEtc, f), []byte(own), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			if err := c.make(rootfs, nodeEtc); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(bundle, "config.json"), []byte(`{"process":{"args":["x"]}}`), 0o644); err != nil {
				t.Fatal(err)
			}
			err := PatchSpec(bundle, SpecOptions{Hosts: "192.0.2.6 chosen-by-the-image\n", Resolver: "192.0.2.6", NetNS: "/x", Cgroup: "/y"})
			for _, f := range []string{"hosts", "resolv.conf"} {
				b, _ := os.ReadFile(filepath.Join(nodeEtc, f))
				if string(b) != own {
					t.Fatalf("DEFEATED: the node's %s was replaced: %q (PatchSpec: %v)", f, b, err)
				}
			}
			if es, _ := os.ReadDir(nodeEtc); len(es) != 2 {
				t.Fatalf("DEFEATED: the node's directory gained a file: %v", es)
			}
			inside := ""
			if err == nil {
				// What PatchSpec wrote is a regular file inside the rootfs.
				p := filepath.Join(rootfs, "etc", "hosts")
				if c.name == "etc is a symlink to a directory inside the root" {
					p = filepath.Join(rootfs, "usr", "etc", "hosts")
				}
				st, lerr := os.Lstat(p)
				if lerr != nil || !st.Mode().IsRegular() {
					t.Fatalf("PatchSpec returned no error, and %s is not a regular file: %v", p, lerr)
				}
				inside = "; hosts written inside the rootfs"
			}
			t.Logf("HELD: the node's files are as they were; PatchSpec: %v%s", err, inside)
		})
	}
}
