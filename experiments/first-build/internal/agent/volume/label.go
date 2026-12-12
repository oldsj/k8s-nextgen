//go:build linux

package volume

// The commands behind the label and the candidate rule (candidate.go; plans/recoverable.md,
// A1): read the group's logical volumes with their tags, write a volume's label, and adopt a
// candidate by renaming it. Reading never changes the machine.

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

// Inventory is every "ngv-" logical volume in the group, set aside or not, with its label,
// its size, the filesystem UUID on its device, and whether it is open or mounted. It changes
// nothing: a logical volume that is not active shows no filesystem.
func (l LVM) Inventory() ([]LV, error) {
	if err := l.Check(); err != nil {
		return nil, err
	}
	out, err := run("lvs", "--noheadings", "--units", "b", "--nosuffix", "--separator", "|", "-o", "lv_name,lv_size,lv_attr,lv_tags", l.VG)
	if err != nil {
		return nil, err
	}
	var all []LV
	for _, ln := range strings.Split(out, "\n") {
		f := strings.Split(strings.TrimSpace(ln), "|")
		if len(f) < 4 || !strings.HasPrefix(f[0], Prefix) {
			continue
		}
		x := LV{VG: l.VG, LV: f[0]}
		switch {
		case strings.HasPrefix(f[0], AsidePrefix):
			x.Aside, x.ID = true, strings.TrimPrefix(f[0], AsidePrefix)
		default:
			x.ID = strings.TrimPrefix(f[0], Prefix)
		}
		x.Size, _ = strconv.ParseInt(strings.TrimSpace(f[1]), 10, 64)
		// lv_attr's sixth character is "o" while the device is open: a mount in any mount
		// namespace holds it open, so a sandbox's bind of a volume the node unmounted counts.
		if a := strings.TrimSpace(f[2]); len(a) >= 6 && a[5] == 'o' {
			x.Open = true
		}
		x.Name, x.FSLabel, x.Was = ParseTags(f[3])
		dev := "/dev/" + l.VG + "/" + x.LV
		if _, err := os.Stat(dev); err == nil {
			x.FSUUID = FSUUID(dev)
			x.Mounted = mountedOf(dev)
		}
		all = append(all, x)
	}
	return all, nil
}

// mountedOf is where dev is mounted in this mount namespace, the first target, or "".
func mountedOf(dev string) string {
	out, err := run("findmnt", "-rn", "-o", "TARGET", "-S", dev)
	if err != nil {
		return ""
	}
	if i := strings.IndexByte(out, '\n'); i >= 0 {
		out = out[:i]
	}
	return strings.TrimSpace(out)
}

// Label makes the volume's logical volume carry its name and its filesystem's UUID, and
// reports whether it changed anything.
func (l LVM) Label(id, name, fs string) (bool, error) {
	lv := l.VG + "/" + Prefix + id
	tags, err := run("lvs", "--noheadings", "-o", "lv_tags", lv)
	if err != nil {
		return false, err
	}
	args := Relabel(tags, name, fs)
	if len(args) == 0 {
		return false, nil
	}
	if _, err := run("lvchange", append(append([]string{"-q"}, args...), lv)...); err != nil {
		return false, fmt.Errorf("labelling %s: %v", lv, err)
	}
	return true, nil
}

// Beside is the candidate rule for a volume the agent is told to make (w): it returns nil
// when the volume's logical volume is there, set aside, or has no candidate, so the caller goes
// on as before; the adopted logical volume when the rule allows one, renamed to the volume's
// identity; or an error that says why nothing was made.
func (l LVM) Beside(w Want, claimed map[string]bool, leave bool, attached map[string]bool) (*LV, error) {
	if err := l.Check(); err != nil {
		return nil, err
	}
	for _, n := range []string{Prefix + w.ID, AsidePrefix + w.ID} {
		if have, err := l.size(n); err != nil || have >= 0 {
			return nil, err
		}
	}
	all, err := l.Inventory()
	if err != nil {
		return nil, err
	}
	// A candidate that is not active shows no filesystem: activate it to read it. Activation
	// changes nothing on the device.
	activated := false
	for _, c := range Candidates(all, w.Name, w.ID, claimed) {
		if c.FSUUID == "" {
			run("lvchange", "-q", "-ay", c.Path())
			activated = true
		}
	}
	if activated {
		run("udevadm", "settle", "--timeout=5")
		if all, err = l.Inventory(); err != nil {
			return nil, err
		}
	}
	c, ok, err := Choose(all, w, claimed, leave, attached)
	if err != nil || !ok {
		return nil, err
	}
	if err := l.adopt(c, w.ID); err != nil {
		return nil, err
	}
	return &c, nil
}

// adopt renames the candidate to the volume's identity. The old identity is written as a tag
// first, so a rename that never happens leaves only a tag.
func (l LVM) adopt(c LV, id string) error {
	args := []string{"-q"}
	if c.Was != "" {
		args = append(args, "--deltag", TagWas+c.Was)
	}
	args = append(args, "--addtag", TagWas+c.ID, c.Path())
	if _, err := run("lvchange", args...); err != nil {
		return fmt.Errorf("adopting %s: %v", c.Path(), err)
	}
	if _, err := run("lvrename", "-q", l.VG, c.LV, Prefix+id); err != nil {
		return fmt.Errorf("adopting %s as %s%s: %v", c.Path(), Prefix, id, err)
	}
	return nil
}
