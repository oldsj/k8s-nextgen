//go:build linux

package volume

// A volume's filesystem frozen for the snapshots of a backup set (plans/release-13.md, decisions 2
// and 3, slice T2). While a filesystem is frozen every write to it waits, through any path to it,
// a sandbox's bind of its data directory included, and only a thaw ends the freeze: it outlives
// the process that froze it (experiments/x7-frozen-snapshot, run 4). lvcreate takes a snapshot
// of a frozen filesystem and leaves it frozen (run 1).
//
// The freeze and the thaw are the kernel's FIFREEZE and FITHAW, the calls fsfreeze(8) makes, on
// the volume's mount point opened read-only. A freeze is refused unless the directory is the
// mount of the volume's own device: a freeze of the filesystem below an unmounted directory
// would freeze the node's own disk. A thaw of a filesystem that is not frozen fails with EINVAL,
// which here means "it was not frozen" and is not an error.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// FIFREEZE and FITHAW, _IOWR('X', 119, int) and _IOWR('X', 120, int) in linux/fs.h: the same
// numbers on amd64 and arm64, the two architectures the build makes.
const (
	fiFreeze = 0xC0045877
	fiThaw   = 0xC0045878
)

// ErrNotMounted is a volume whose device is not mounted at the directory given: nothing writes
// to it there, and it is not frozen.
var ErrNotMounted = errors.New("not mounted")

// Freeze freezes the filesystem of the device dev, mounted at dir. It returns ErrNotMounted,
// wrapped, and freezes nothing when dir is not dev's mount.
func Freeze(dir, dev string) error {
	var ds unix.Stat_t
	if err := unix.Stat(dev, &ds); err != nil {
		return fmt.Errorf("reading the volume's device %s: %v", dev, err)
	}
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return fmt.Errorf("%w: %s is not there", ErrNotMounted, dir)
		}
		return fmt.Errorf("opening %s: %v", dir, err)
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return fmt.Errorf("reading %s: %v", dir, err)
	}
	// The open directory is the device's own filesystem, so the freeze below acts on it and on
	// nothing else, whatever is mounted at dir after this check.
	if uint64(st.Dev) != uint64(ds.Rdev) {
		return fmt.Errorf("%w: %s is not the mount of %s", ErrNotMounted, dir, dev)
	}
	if err := unix.IoctlSetInt(fd, fiFreeze, 0); err != nil {
		return fmt.Errorf("freezing the filesystem at %s: %v", dir, err)
	}
	return nil
}

// Thaw thaws the filesystem mounted at dir and says whether it was frozen. A directory that is
// not a mount point, or not there, is left alone: (false, nil).
func Thaw(dir string) (bool, error) {
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return false, nil
		}
		return false, fmt.Errorf("opening %s: %v", dir, err)
	}
	defer unix.Close(fd)
	var st, up unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return false, fmt.Errorf("reading %s: %v", dir, err)
	}
	if err := unix.Stat(filepath.Dir(dir), &up); err != nil {
		return false, fmt.Errorf("reading %s: %v", filepath.Dir(dir), err)
	}
	if st.Dev == up.Dev {
		return false, nil // not a mount point: the filesystem is the one below, not a volume's
	}
	switch err := unix.IoctlSetInt(fd, fiThaw, 0); {
	case err == nil:
		return true, nil
	case errors.Is(err, unix.EINVAL):
		return false, nil // it was not frozen
	default:
		return false, fmt.Errorf("thawing the filesystem at %s: %v", dir, err)
	}
}

// ThawUnder thaws every volume mounted in a directory of base (the agent's DIR/volumes), and
// returns the directories it found frozen and the errors of those it could not thaw.
func ThawUnder(base string) (thawed []string, errs []error) {
	ents, err := os.ReadDir(base)
	if err != nil {
		if !errors.Is(err, os.ErrNotExist) {
			errs = append(errs, err)
		}
		return nil, errs
	}
	for _, e := range ents {
		if !e.IsDir() {
			continue
		}
		d := filepath.Join(base, e.Name())
		was, err := Thaw(d)
		if err != nil {
			errs = append(errs, err)
		}
		if was {
			thawed = append(thawed, d)
		}
	}
	return thawed, errs
}
