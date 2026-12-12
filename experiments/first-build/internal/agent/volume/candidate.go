package volume

// The label and the candidate rule (plans/recoverable.md, A1). This file has no build tag, so
// the rule's tests run on any machine; the commands that read and change LVM are in label.go.
//
// The label. Each time the agent makes a volume ready it writes two LVM tags on its logical
// volume: the name the control plane gave it in the Assign ("home/db": the tenant's path below
// the root, then the volume's name) and the UUID of its filesystem. A fresh store gives the
// same declaration a new identity; the label is what says which logical volume held it before.
//
// The rule. Told to make a new volume whose logical volume is not there, the agent first looks
// for a candidate: a logical volume labelled with the same name, not set aside, and claimed by
// no volume in the Assign. With a candidate it never makes an empty volume. It adopts the
// candidate only with leave for that name, and only when exactly one candidate exists, its
// filesystem is the labelled one, it is at least the declared size, and nothing holds it open
// (no mount in any namespace, no running instance). Anything else is a report of missing whose
// sentence names the logical volumes found and the ways on.

import (
	"fmt"
	"sort"
	"strings"
)

// The tags. LVM accepts letters, digits and "_+.-/=!:#&" in a tag (lvm(8)); a name is
// lower-case letters, digits, hyphens and "/", and a UUID is hexadecimal digits and hyphens.
const (
	Prefix      = "ngv-"       // a volume's logical volume is Prefix + its identity
	AsidePrefix = "ngv-aside-" // and once set aside, AsidePrefix + its identity

	TagName = "nextgen.name=" // the volume's name from the Assign, "home/db"
	TagFS   = "nextgen.fs="   // the filesystem's UUID when the volume was last made ready
	TagWas  = "nextgen.was="  // the identity the logical volume had before it was adopted
)

// LV is one of the node's "ngv-" logical volumes, as `nextgen agent volumes` lists it.
type LV struct {
	VG      string `json:"volume_group"`
	LV      string `json:"lv"`         // "ngv-<id>", or "ngv-aside-<id>" when set aside
	ID      string `json:"id"`         // the identity in its name
	Aside   bool   `json:"aside"`      // renamed for a later purge
	Name    string `json:"name"`       // the label, "home/db"; "" when unlabelled
	FSLabel string `json:"fs_label"`   // the labelled filesystem UUID; "" when unlabelled
	FSUUID  string `json:"fs_uuid"`    // the filesystem UUID on the device now; "" for none or not readable
	Size    int64  `json:"size_bytes"` // the logical volume's size
	Open    bool   `json:"open"`       // the device is open: mounted in any mount namespace, or held by a process
	Mounted string `json:"mounted"`    // where it is mounted in the node's own mount namespace; "" for nowhere
	Was     string `json:"was"`        // the identity before it was adopted; "" if never adopted
}

// FSMatches says the filesystem on the device is the labelled one.
func (l LV) FSMatches() bool { return l.FSLabel != "" && l.FSUUID == l.FSLabel }

// Path is VG/LV, as a person types it to lvs or lvrename.
func (l LV) Path() string { return l.VG + "/" + l.LV }

// Candidates is every logical volume labelled name, not set aside, whose identity is neither
// own (the volume being made) nor claimed by a volume in the Assign. Sorted by name.
func Candidates(all []LV, name, own string, claimed map[string]bool) []LV {
	var out []LV
	for _, l := range all {
		if l.Aside || l.Name == "" || l.Name != name || l.ID == own || claimed[l.ID] {
			continue
		}
		out = append(out, l)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].LV < out[j].LV })
	return out
}

// Want is the volume the agent is told to make: its identity, its name and its declared size.
type Want struct {
	ID   string
	Name string
	Size int64
}

// Choose applies the rule. With no candidate it returns ok false and no error: the volume is
// made as before. With leave and one candidate that passes every check it returns the
// candidate and ok true. Otherwise it returns an error, one sentence a person can act on, and
// the agent makes nothing. attached is the identities of volumes a running instance on this
// node has.
func Choose(all []LV, w Want, claimed map[string]bool, leave bool, attached map[string]bool) (LV, bool, error) {
	cs := Candidates(all, w.Name, w.ID, claimed)
	switch {
	case len(cs) == 0:
		return LV{}, false, nil
	case len(cs) > 1:
		var ps []string
		for _, c := range cs {
			ps = append(ps, c.Path())
		}
		return LV{}, false, fmt.Errorf("%d logical volumes are labelled %s: %s; none is adopted, and no empty volume is made beside them: "+
			"set aside by hand each one that is not this volume's data (lvrename VG ngv-ID ngv-aside-ID), then give leave to adopt the one left (--adopt-volume %s)",
			len(cs), w.Name, strings.Join(ps, ", "), w.Name)
	}
	c := cs[0]
	aside := fmt.Sprintf("lvrename %s %s %s%s", c.VG, c.LV, AsidePrefix, c.ID)
	if !leave {
		return LV{}, false, fmt.Errorf("the logical volume %s is labelled %s and holds that volume's data from an earlier store; "+
			"no empty volume is made beside it: give the agent leave to adopt it (--adopt-volume %s), or set it aside by hand (%s) for an empty volume",
			c.Path(), w.Name, w.Name, aside)
	}
	switch {
	case c.Open || c.Mounted != "" || attached[c.ID]:
		where := "open: mounted in another mount namespace or held by a process, such as an instance of an earlier store still running"
		switch {
		case attached[c.ID]:
			where = "attached by a running instance on this node"
		case c.Mounted != "":
			where = "mounted at " + c.Mounted
		}
		return LV{}, false, fmt.Errorf("the logical volume %s, labelled %s, is %s; it is not adopted while something may write to it, and no empty volume is made beside it: "+
			"stop every execution (nextgen agent clean) and unmount it, and the agent tries again", c.Path(), w.Name, where)
	case c.FSLabel == "" || !c.FSMatches():
		got := "no filesystem the node can read"
		if c.FSUUID != "" {
			got = "filesystem " + c.FSUUID
		}
		return LV{}, false, fmt.Errorf("the logical volume %s is labelled %s with filesystem %q, but holds %s; it is not adopted, and no empty volume is made beside it: "+
			"restore it, or set it aside by hand (%s)", c.Path(), w.Name, c.FSLabel, got, aside)
	case c.Size < w.Size:
		return LV{}, false, fmt.Errorf("the logical volume %s, labelled %s, holds %d bytes, less than the declared %d; it is not adopted (a volume is never resized), "+
			"and no empty volume is made beside it: declare the volume at %d bytes or less, or set it aside by hand (%s)", c.Path(), w.Name, c.Size, w.Size, c.Size, aside)
	}
	return c, true, nil
}

// ParseTags reads LVM's lv_tags column (comma-separated) into the label's three values.
func ParseTags(s string) (name, fs, was string) {
	for _, t := range strings.Split(strings.TrimSpace(s), ",") {
		switch {
		case strings.HasPrefix(t, TagName):
			name = strings.TrimPrefix(t, TagName)
		case strings.HasPrefix(t, TagFS):
			fs = strings.TrimPrefix(t, TagFS)
		case strings.HasPrefix(t, TagWas):
			was = strings.TrimPrefix(t, TagWas)
		}
	}
	return name, fs, was
}

// Relabel is the lvchange arguments that make a logical volume's tags carry name and fs: each
// of the label's tags with another value is deleted, and each missing one added. Empty when
// the label is already right.
func Relabel(tags, name, fs string) []string {
	var args, list []string
	have := map[string]bool{}
	for _, t := range strings.Split(strings.TrimSpace(tags), ",") {
		if t != "" {
			have[t] = true
			list = append(list, t)
		}
	}
	sort.Strings(list)
	for _, kv := range [][2]string{{TagName, name}, {TagFS, fs}} {
		if kv[1] == "" {
			continue
		}
		want := kv[0] + kv[1]
		for _, t := range list {
			if strings.HasPrefix(t, kv[0]) && t != want {
				args = append(args, "--deltag", t)
			}
		}
		if !have[want] {
			args = append(args, "--addtag", want)
		}
	}
	return args
}
