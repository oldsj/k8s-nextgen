package volume

import (
	"strings"
	"testing"
)

// The candidate rule (plans/recoverable.md, A1): one candidate is adopted with leave; two, a
// mounted or open one, a wrong filesystem and too small a volume are each refused, and a
// refusal makes nothing.
func TestChoose(t *testing.T) {
	const name, fs = "home/pg-data", "11111111-2222-3333-4444-555555555555"
	old := LV{VG: "vg", LV: "ngv-old", ID: "old", Name: name, FSLabel: fs, FSUUID: fs, Size: 512 << 20}
	w := Want{ID: "new", Name: name, Size: 512 << 20}
	with := func(f func(*LV)) LV { l := old; f(&l); return l }
	cases := []struct {
		what     string
		all      []LV
		leave    bool
		attached map[string]bool
		claimed  map[string]bool
		adopt    bool
		refused  string // a part of the refusal; "" for none
	}{
		{what: "no candidate: made as before", all: []LV{with(func(l *LV) { l.Name = "home/other" })}},
		{what: "an unlabelled volume is no candidate", all: []LV{with(func(l *LV) { l.Name, l.FSLabel = "", "" })}},
		{what: "a volume set aside is no candidate", all: []LV{with(func(l *LV) { l.Aside, l.LV = true, "ngv-aside-old" })}},
		{what: "a volume the Assign claims is no candidate", all: []LV{old}, claimed: map[string]bool{"old": true}},
		{what: "one candidate, with leave: adopted", all: []LV{old}, leave: true, adopt: true},
		{what: "one candidate, no leave", all: []LV{old}, refused: "give the agent leave to adopt it (--adopt-volume home/pg-data)"},
		{what: "two candidates", all: []LV{old, with(func(l *LV) { l.LV, l.ID = "ngv-other", "other" })}, leave: true,
			refused: "2 logical volumes are labelled home/pg-data: vg/ngv-old, vg/ngv-other; none is adopted"},
		{what: "mounted on the node", all: []LV{with(func(l *LV) { l.Mounted, l.Open = "/mnt/x", true })}, leave: true, refused: "is mounted at /mnt/x; it is not adopted"},
		{what: "open in another namespace", all: []LV{with(func(l *LV) { l.Open = true })}, leave: true, refused: "is open: mounted in another mount namespace"},
		{what: "attached by a running instance", all: []LV{old}, leave: true, attached: map[string]bool{"old": true}, refused: "attached by a running instance"},
		{what: "a filesystem that is not the labelled one", all: []LV{with(func(l *LV) { l.FSUUID = "99999999-2222-3333-4444-555555555555" })}, leave: true,
			refused: "but holds filesystem 99999999-2222-3333-4444-555555555555; it is not adopted"},
		{what: "no filesystem", all: []LV{with(func(l *LV) { l.FSUUID = "" })}, leave: true, refused: "but holds no filesystem the node can read"},
		{what: "too small", all: []LV{with(func(l *LV) { l.Size = 256 << 20 })}, leave: true, refused: "less than the declared 536870912; it is not adopted"},
		{what: "larger than declared: adopted", all: []LV{with(func(l *LV) { l.Size = 1 << 30 })}, leave: true, adopt: true},
	}
	for _, c := range cases {
		got, ok, err := Choose(c.all, w, c.claimed, c.leave, c.attached)
		switch {
		case c.refused != "":
			if err == nil || ok || !strings.Contains(err.Error(), c.refused) {
				t.Errorf("%s: got ok %v, err %v; want a refusal with %q", c.what, ok, err, c.refused)
			}
			if err != nil && !strings.Contains(err.Error(), "no empty volume is made") {
				t.Errorf("%s: the refusal does not say no empty volume is made: %v", c.what, err)
			}
		case c.adopt:
			if err != nil || !ok || got.ID != "old" {
				t.Errorf("%s: got %+v, ok %v, err %v; want old adopted", c.what, got, ok, err)
			}
		default:
			if err != nil || ok {
				t.Errorf("%s: got ok %v, err %v; want nothing chosen and no refusal", c.what, ok, err)
			}
		}
	}
}

func TestRelabel(t *testing.T) {
	if a := Relabel("nextgen.name=home/db,nextgen.fs=u1", "home/db", "u1"); len(a) != 0 {
		t.Errorf("a right label: %v, want nothing", a)
	}
	a := strings.Join(Relabel("nextgen.fs=u0,other", "home/db", "u1"), " ")
	if a != "--addtag nextgen.name=home/db --deltag nextgen.fs=u0 --addtag nextgen.fs=u1" {
		t.Errorf("got %q", a)
	}
	if n, f, w := ParseTags("nextgen.was=x,nextgen.name=home/db,nextgen.fs=u1"); n != "home/db" || f != "u1" || w != "x" {
		t.Errorf("ParseTags: %q %q %q", n, f, w)
	}
}
