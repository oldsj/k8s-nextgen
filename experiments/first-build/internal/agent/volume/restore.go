//go:build linux

package volume

// A volume made from a backup (plans/lose-the-machine.md, L5): the logical volume is made with a
// mark that says it is being restored, formatted, filled from the backup, and only then given
// its label, in one LVM metadata change that also takes the mark away. So a logical volume that
// carries the mark is half made: it is not a volume, nothing mounts it for an instance, and the
// next try formats it again and starts the restore over. Nothing else in the build formats a
// device that already holds a filesystem, and this package formats one only when it carries the
// mark.

import (
	"fmt"
	"os"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

const (
	// TagRestoring marks a logical volume being made from a backup: the run's identity.
	TagRestoring = "nextgen.restoring="
	// TagFrom is kept on a logical volume made from a backup: the backup's identifier.
	TagFrom = "nextgen.from="
)

// Marks is what a volume's logical volume says of how it was made.
type Marks struct {
	Exists    bool   // ngv-ID is in the group
	Restoring string // the run that is making it from a backup and has not finished; "" for none
	From      string // the backup it was made from; "" when not made from one
	Name      string // its label's name; "" when unlabelled
}

// Marks reads the marks of the volume id's logical volume.
func (l LVM) Marks(id string) (Marks, error) {
	if err := l.Check(); err != nil {
		return Marks{}, err
	}
	have, err := l.size(Prefix + id)
	if err != nil || have < 0 {
		return Marks{}, err
	}
	out, err := run("lvs", "--noheadings", "-o", "lv_tags", l.VG+"/"+Prefix+id)
	if err != nil {
		return Marks{}, err
	}
	m := Marks{Exists: true}
	for _, t := range strings.Split(strings.TrimSpace(out), ",") {
		switch {
		case strings.HasPrefix(t, TagRestoring):
			m.Restoring = strings.TrimPrefix(t, TagRestoring)
		case strings.HasPrefix(t, TagFrom):
			m.From = strings.TrimPrefix(t, TagFrom)
		case strings.HasPrefix(t, TagName):
			m.Name = strings.TrimPrefix(t, TagName)
		}
	}
	return m, nil
}

// CreateRestoring makes the volume id's logical volume, thick, of at least size bytes, carrying
// the mark of run, and returns its device. The mark is written by the same lvcreate, so there is
// no instant at which the new logical volume is unmarked.
func (l LVM) CreateRestoring(id string, size int64, run string) (string, error) {
	if err := l.Check(); err != nil {
		return "", err
	}
	name := Prefix + id
	if have, err := l.size(name); err != nil || have >= 0 {
		if err == nil {
			err = fmt.Errorf("the logical volume %s/%s is there already", l.VG, name)
		}
		return "", err
	}
	if _, err := runCmd("lvcreate", "-q", "-y", "--type", "linear", "-L", strconv.FormatInt(size, 10)+"b",
		"--addtag", TagRestoring+run, "-n", name, l.VG); err != nil {
		return "", fmt.Errorf("making %s/%s of %d bytes: %v", l.VG, name, size, err)
	}
	return l.waitDev(id)
}

// waitDev waits for the volume's device node.
func (l LVM) waitDev(id string) (string, error) {
	dev := l.Dev(id)
	for i := 0; i < 50; i++ {
		if _, err := os.Stat(dev); err == nil {
			return dev, nil
		}
		if i == 0 {
			runCmd("lvchange", "-q", "-ay", l.VG+"/"+Prefix+id)
			runCmd("udevadm", "settle", "--timeout=5")
		}
		unix.Nanosleep(&unix.Timespec{Nsec: 100e6}, nil)
	}
	return "", fmt.Errorf("%s did not appear (udev)", dev)
}

// FormatRestoring unmounts the half-made volume id from dir and from anywhere else in this mount
// namespace, and formats its device afresh, removing whatever a cut restore left. It refuses a
// logical volume that does not carry the mark of a restore, or that carries a label's name.
func (l LVM) FormatRestoring(id, dir string) (string, error) {
	m, err := l.Marks(id)
	if err != nil {
		return "", err
	}
	if !m.Exists || m.Restoring == "" || m.Name != "" {
		return "", fmt.Errorf("the logical volume %s/%s%s does not carry the mark of a restore that has not finished; it is not formatted", l.VG, Prefix, id)
	}
	dev, err := l.waitDev(id)
	if err != nil {
		return "", err
	}
	if mountedAt(dir) != "" {
		if err := Unmount(dir); err != nil {
			return "", err
		}
	}
	for t := mountedOf(dev); t != ""; t = mountedOf(dev) {
		if err := Unmount(t); err != nil {
			return "", err
		}
	}
	if _, err := runCmd("mkfs.ext4", "-q", "-F", "-m", "0", dev); err != nil {
		return "", fmt.Errorf("formatting %s: %v", dev, err)
	}
	if sig, err := signature(dev); err != nil || sig != "ext4" {
		return "", fmt.Errorf("%s: no ext4 signature after formatting (%q, %v)", dev, sig, err)
	}
	return dev, nil
}

// MountRestoring mounts the half-made volume's filesystem at dir, as a volume is mounted, and
// makes nothing in it: the restore makes the data directory.
func MountRestoring(dev, dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if _, err := runCmd("mount", "-t", "ext4", "-o", MountOptions, dev, dir); err != nil {
		return fmt.Errorf("mounting %s: %v", dev, err)
	}
	return nil
}

// FinishRestore gives the restored volume id its label and the backup it was made from, and takes
// the mark away, in one lvchange: one change of the group's metadata. From then it is a volume.
func (l LVM) FinishRestore(id, name, fs, from string) error {
	lv := l.VG + "/" + Prefix + id
	tags, err := runCmd("lvs", "--noheadings", "-o", "lv_tags", lv)
	if err != nil {
		return err
	}
	args := append([]string{"-q"}, Relabel(tags, name, fs)...)
	for _, t := range strings.Split(strings.TrimSpace(tags), ",") {
		if strings.HasPrefix(t, TagRestoring) || (strings.HasPrefix(t, TagFrom) && t != TagFrom+from) {
			args = append(args, "--deltag", t)
		}
	}
	args = append(args, "--addtag", TagFrom+from, lv)
	if _, err := runCmd("lvchange", args...); err != nil {
		return fmt.Errorf("labelling %s: %v", lv, err)
	}
	return nil
}

// runCmd is run, named apart so that a parameter called run does not hide it.
func runCmd(name string, args ...string) (string, error) { return run(name, args...) }
