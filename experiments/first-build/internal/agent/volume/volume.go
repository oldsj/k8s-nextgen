//go:build linux

// Package volume keeps a node's Pinned volumes: a thick logical volume each, in the volume
// group the agent is given, formatted ext4 once and mounted on the node (plans/home-trial.md,
// C1).
//
// Names. A volume's logical volume is "ngv-<id>", from the volume's id alone, so a name
// never collides and says nothing about the workload. A deleted volume is renamed
// "ngv-aside-<id>" for a later purge. Nothing in this package removes a logical volume.
//
// Formatting. A device is formatted only when `blkid -p` finds no signature of any kind on
// it. A device with an ext4 signature is mounted as it is. Any other signature (another
// filesystem, LUKS, a partition table, RAID) is an error, and the device is left untouched.
//
// The filesystem is ext4, mounted rw,nodev,nosuid,noatime,data=ordered,barrier=1,
// errors=remount-ro:
//   - data=ordered with barriers: an fsync returns only after the data and the journal
//     commit have reached the device, with a cache flush, so an acknowledged write survives a
//     power cut on a disk that honours flushes.
//   - errors=remount-ro: a damaged filesystem stops taking writes rather than carrying on.
//   - The journal is replayed at the next mount after an unclean stop.
//   - mkfs -m 0: none of the declared size is reserved for root.
package volume

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/oldsj/k8s-nextgen/internal/agent/beneath"
)

const (
	// Prefix and AsidePrefix are in candidate.go, which builds on every system.

	// DataDir is the subdirectory of the filesystem an instance sees at its mount path. The
	// root of the filesystem holds lost+found, which stops initdb and other tools that want an
	// empty directory, so it is never passed in.
	DataDir      = "data"
	MountOptions = "rw,nodev,nosuid,noatime,data=ordered,barrier=1,errors=remount-ro"
)

// LVM is a node's volume group.
type LVM struct{ VG string }

// run runs a command and returns its output, or an error with its first line of stderr.
func run(name string, args ...string) (string, error) {
	var out, errb bytes.Buffer
	c := exec.Command(name, args...)
	c.Stdout, c.Stderr = &out, &errb
	if err := c.Run(); err != nil {
		msg := strings.TrimSpace(errb.String())
		if i := strings.IndexByte(msg, '\n'); i >= 0 {
			msg = msg[:i]
		}
		if msg == "" {
			msg = err.Error()
		}
		return out.String(), fmt.Errorf("%s: %s", name, strings.TrimSpace(msg))
	}
	return out.String(), nil
}

// ErrNoGroup is a volume group that is not there, or not yet: after a boot its disk may not
// have been found. It means "not ready", never "the volume is gone".
var ErrNoGroup = errors.New("no volume group")

// ErrGone is a volume made before whose logical volume or filesystem is not there.
var ErrGone = errors.New("volume gone")

// Check says whether the volume group exists, in words a person can act on.
func (l LVM) Check() error {
	if l.VG == "" {
		return fmt.Errorf("%w: this node has no place for volumes: on its machine, sudo ./nextgen/install --data DISK (an empty disk) or --data file:SIZE (a file on the system disk) gives it one", ErrNoGroup)
	}
	if _, err := run("vgs", "--noheadings", "-o", "vg_name", l.VG); err != nil {
		return fmt.Errorf("%w: volume group %s is not on this node, or not yet (the agent's --volume-group): %v", ErrNoGroup, l.VG, err)
	}
	return nil
}

// Dev is the device path of a volume's logical volume.
func (l LVM) Dev(id string) string { return "/dev/" + l.VG + "/" + Prefix + id }

// List returns the ids of the active and the aside volumes in the group.
func (l LVM) List() (active, aside []string, err error) {
	out, err := run("lvs", "--noheadings", "-o", "lv_name", l.VG)
	if err != nil {
		return nil, nil, err
	}
	for _, f := range strings.Fields(out) {
		switch {
		case strings.HasPrefix(f, AsidePrefix):
			aside = append(aside, strings.TrimPrefix(f, AsidePrefix))
		case strings.HasPrefix(f, Prefix):
			active = append(active, strings.TrimPrefix(f, Prefix))
		}
	}
	return active, aside, nil
}

// size is the logical volume's size in bytes, or -1 when it does not exist.
func (l LVM) size(name string) (int64, error) {
	out, err := run("lvs", "--noheadings", "--units", "b", "--nosuffix", "-o", "lv_size", l.VG+"/"+name)
	if err != nil {
		if strings.Contains(err.Error(), "not found") || strings.Contains(err.Error(), "Failed to find") {
			return -1, nil
		}
		return 0, err
	}
	return strconv.ParseInt(strings.TrimSpace(out), 10, 64)
}

// Ensure returns the volume's device path. When the logical volume is not there it makes
// one, thick, of at least size bytes (LVM rounds up to its extent size), but only when
// create is set: a volume made before is never made again, empty, under the same id.
func (l LVM) Ensure(id string, size int64, create bool) (string, error) {
	if err := l.Check(); err != nil {
		return "", err
	}
	name := Prefix + id
	have, err := l.size(name)
	if err != nil {
		return "", err
	}
	switch {
	case have < 0:
		if as, _ := l.size(AsidePrefix + id); as >= 0 {
			return "", fmt.Errorf("volume %s was set aside (%s/%s); it is not made again", id, l.VG, AsidePrefix+id)
		}
		if !create {
			return "", fmt.Errorf("%w: the logical volume %s/%s is not in the group, and this volume was made before; "+
				"it is not made again empty: restore it, or acknowledge the loss with volume replace --empty", ErrGone, l.VG, name)
		}
		if _, err := run("lvcreate", "-q", "-y", "--type", "linear", "-L", strconv.FormatInt(size, 10)+"b", "-n", name, l.VG); err != nil {
			return "", fmt.Errorf("making %s/%s of %d bytes: %v", l.VG, name, size, err)
		}
	case have < size:
		return "", fmt.Errorf("%s/%s holds %d bytes, less than the declared %d; it is not resized", l.VG, name, have, size)
	}
	dev := l.Dev(id)
	for i := 0; i < 50; i++ {
		if _, err := os.Stat(dev); err == nil {
			return dev, nil
		}
		if i == 0 {
			// After a boot the logical volume may not be active yet, if the agent starts
			// before LVM's own activation: activate it here. It is a no-op when active.
			run("lvchange", "-q", "-ay", l.VG+"/"+name)
			run("udevadm", "settle", "--timeout=5")
		}
		time.Sleep(100 * time.Millisecond)
	}
	return "", fmt.Errorf("%s did not appear (udev)", dev)
}

// signature is what `blkid -p` finds on the device: "" for nothing at all.
func signature(dev string) (string, error) {
	out, err := exec.Command("blkid", "-p", "-o", "export", dev).Output()
	var xe *exec.ExitError
	if errors.As(err, &xe) && xe.ExitCode() == 2 {
		return "", nil // no signature
	}
	if err != nil {
		return "", fmt.Errorf("blkid -p %s: %v", dev, err)
	}
	kv := map[string]string{}
	for _, ln := range strings.Split(string(out), "\n") {
		if k, v, ok := strings.Cut(ln, "="); ok {
			kv[k] = v
		}
	}
	for _, k := range []string{"TYPE", "PTTYPE"} {
		if kv[k] != "" {
			return kv[k], nil
		}
	}
	return "unknown", nil
}

// mountedAt returns the device number mounted at dir, or "".
// Mounted reports whether something is mounted at dir.
func Mounted(dir string) bool { return mountedAt(dir) != "" }

func mountedAt(dir string) string {
	out, err := exec.Command("findmnt", "-rn", "-o", "MAJ:MIN", "--mountpoint", dir).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func devNum(dev string) (string, error) {
	var st unix.Stat_t
	if err := unix.Stat(dev, &st); err != nil {
		return "", err
	}
	return fmt.Sprintf("%d:%d", unix.Major(st.Rdev), unix.Minor(st.Rdev)), nil
}

// FSUUID is the filesystem UUID on dev, or "".
func FSUUID(dev string) string {
	out, err := exec.Command("blkid", "-p", "-s", "UUID", "-o", "value", dev).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

// Mount mounts dev at dir and makes the data subdirectory. It formats dev first only when
// format is set and dev carries no signature at all. When uuid is not "", the filesystem must
// be that one. A dev already mounted at dir is left as it is. It returns the path to pass
// into the sandbox.
func Mount(dev, dir string, format bool, uuid string) (string, error) {
	return MountOwned(dev, dir, format, uuid, -1, -1)
}

// MountOwned is Mount, and when it formats dev, the new data subdirectory is owned by uid and
// gid (a workload's user). -1 leaves it owned by root. A volume formatted before keeps its
// owner: nothing is changed on an existing filesystem.
func MountOwned(dev, dir string, format bool, uuid string, uid, gid int) (string, error) {
	want, err := devNum(dev)
	if err != nil {
		return "", err
	}
	data := filepath.Join(dir, DataDir)
	switch got := mountedAt(dir); {
	case got == want:
		return data, dataDir(dir, -1, -1)
	case got != "":
		return "", fmt.Errorf("%s has another device mounted (%s)", dir, got)
	}
	if out, _ := exec.Command("findmnt", "-rn", "-o", "TARGET", "-S", dev).Output(); len(bytes.TrimSpace(out)) > 0 {
		return "", fmt.Errorf("%s is already mounted at %s", dev, strings.TrimSpace(string(out)))
	}
	sig, err := signature(dev)
	if err != nil {
		return "", err
	}
	made := false
	switch {
	case sig == "" && !format:
		return "", fmt.Errorf("%w: %s holds no filesystem, and this volume was made before; it is not formatted again: "+
			"restore it, or acknowledge the loss with volume replace --empty", ErrGone, dev)
	case sig == "":
		made = true
		if _, err := run("mkfs.ext4", "-q", "-m", "0", dev); err != nil {
			return "", fmt.Errorf("formatting %s: %v", dev, err)
		}
		if sig, err = signature(dev); err != nil || sig != "ext4" {
			return "", fmt.Errorf("%s: no ext4 signature after formatting (%q, %v)", dev, sig, err)
		}
	case sig == "ext4":
	default:
		return "", fmt.Errorf("%s carries a %s signature, not ext4; the agent formats only a device with no signature at all, and left it untouched", dev, sig)
	}
	if got := FSUUID(dev); uuid != "" && got != uuid {
		return "", fmt.Errorf("%w: %s holds filesystem %q, not %s, the one made for this volume; it is not mounted: "+
			"restore it, or acknowledge the loss with volume replace --empty", ErrGone, dev, got, uuid)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	if _, err := run("mount", "-t", "ext4", "-o", MountOptions, dev, dir); err != nil {
		return "", fmt.Errorf("mounting %s: %v", dev, err)
	}
	if !made {
		uid, gid = -1, -1
	}
	if err := dataDir(dir, uid, gid); err != nil {
		return "", err
	}
	return data, nil
}

// dataDir makes the data subdirectory of the volume mounted at dir, and with uid not -1
// gives it to uid and gid. The filesystem's content is the workload's, or whatever was
// restored onto the device, and the path of data is later given to runsc as a bind source,
// which follows a symlink the ordinary way: so data must be a real directory in this
// filesystem. A symlink there is an error, and neither it nor its target is changed.
func dataDir(dir string, uid, gid int) error {
	r, err := beneath.OpenNoLinks(dir)
	if err != nil {
		return err
	}
	defer r.Close()
	if err := r.MkdirAll(DataDir, 0o755); err != nil {
		return err
	}
	if uid >= 0 {
		if err := r.Chown(DataDir, uid, gid); err != nil {
			return fmt.Errorf("giving %s to user %d:%d: %v", filepath.Join(dir, DataDir), uid, gid, err)
		}
	}
	return nil
}

// Aside unmounts the volume, if it is mounted at dir, and renames its logical volume for a
// later purge. The data is kept.
func (l LVM) Aside(id, dir string) error {
	if mountedAt(dir) != "" {
		if _, err := run("umount", dir); err != nil {
			return err
		}
	}
	os.Remove(dir)
	if have, err := l.size(Prefix + id); err != nil || have < 0 {
		return err // already aside, or never made
	}
	_, err := run("lvrename", "-q", l.VG, Prefix+id, AsidePrefix+id)
	return err
}
