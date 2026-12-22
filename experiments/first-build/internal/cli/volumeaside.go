package cli

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// VolumeAsideUsage is `volume aside`'s usage.
const VolumeAsideUsage = "volume aside list | volume aside remove NAME... [--plan] | volume aside remove --older-than DURATION [--plan]   (as root on the node: the copies set aside on this node when a volume was deleted or restored, logical volumes ngv-aside-ID in its volume group, with the room each takes. remove takes only those: it exits 2 and removes nothing when any name given is anything else. Nothing is removed unless asked)"

// `nextgen volume aside list|remove` (plans/home-in-shadow.d/room1.md): the copies set aside
// on this node, and their removal, run as root on the node, as `nextgen backup list` is.
//
// A volume that is deleted, as `volume restore` deletes the volume it replaces, is set aside
// by its node: the agent renames its logical volume to ngv-aside-ID and never removes it
// (internal/agent/agent/volumes.go, aside). Each copy keeps the volume's whole size in the
// node's volume group, and nothing frees it by itself. list prints each, with the volume and
// tenant it was, when it was set aside and its size, and the room free in the group; remove
// removes those named, or those set aside longer ago than --older-than; --plan prints what it
// would remove and removes nothing.
//
// A name is a copy set aside, and may be removed, only when all of these hold (asideWhy):
//  1. it is a logical volume in this node's volume group now (lvs), named ngv-aside- followed by
//     a volume's identity;
//  2. LVM says it is a plain logical volume, not open (the sixth attribute is not "o": no mount
//     in any namespace, no process holds it), and not a snapshot or the origin of one (the first
//     attribute is "-");
//  3. the store holds no volume of that identity that is live or being deleted: the store says
//     the volume is retired (deleted, and set aside by its node), or it holds nothing of that
//     identity at all (a copy set aside under an earlier store). A read of the store that fails
//     refuses the name, and remove needs a credential that reads the root tenant, so that a
//     volume of any tenant is seen and an identity hidden from a narrower credential is not
//     taken for one the store does not hold.
//
// Anything else is refused with the reason, and when any name given is refused nothing is
// removed. What it removes is the logical volume lvs listed under the name given, by lvremove
// without --force, which itself refuses a logical volume that is open.
func VolumeAside(args []string) int {
	if len(args) == 0 || (args[0] != "list" && args[0] != "remove") {
		return usageErr("volume aside", "usage: nextgen "+VolumeAsideUsage)
	}
	verb := args[0]
	fs := flag.NewFlagSet("volume aside "+verb, flag.ContinueOnError)
	etc := fs.String("etc", installDir, "the install's settings folder: agent.env names the node's volume group")
	vgFlag := fs.String("volume-group", "", "the node's volume group (default: NEXTGEN_VOLUME_GROUP in agent.env)")
	planOnly := fs.Bool("plan", false, "print what would be removed, and remove nothing")
	older := fs.Duration("older-than", 0, "remove the copies set aside longer ago than this, by the store's time (remove only)")
	cf := connFlags(fs)
	pos, err := Parse(fs, args[1:])
	switch {
	case err != nil:
	case verb == "list" && (len(pos) > 0 || *older != 0 || *planOnly):
		err = errors.New("list takes no name, --older-than or --plan")
	case verb == "remove" && (len(pos) == 0) == (*older == 0):
		err = errors.New("remove takes the names to remove, or --older-than DURATION, not both")
	case *older < 0:
		err = errors.New("--older-than is a positive duration")
	}
	if err != nil {
		return usageErr("volume aside", fmt.Sprintf("%v; usage: nextgen %s", err, VolumeAsideUsage))
	}
	stop := func(format string, a ...any) int {
		fmt.Fprintf(Err, "nextgen volume aside %s: "+format+"\n", append([]any{verb}, a...)...)
		return ExitError
	}
	env, _ := readSettings(filepath.Join(*etc, "agent.env"))
	vg, node := *vgFlag, env["NEXTGEN_NODE"]
	if vg == "" {
		vg = env["NEXTGEN_VOLUME_GROUP"]
	}
	if vg == "" {
		return stop("this node names no volume group: %s/agent.env has no NEXTGEN_VOLUME_GROUP (run this as root on the node, or give --volume-group VG)", *etc)
	}
	if node == "" {
		node = "(this node)"
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	g, err := readAside(vg)
	if err != nil {
		return stop("%v (run this as root on the node)", err)
	}
	g.node = node
	for _, l := range g.lvs {
		if strings.HasPrefix(l.lv, volume.AsidePrefix) {
			l.lookup(cx, c)
		}
	}
	if verb == "list" {
		g.print()
		return ExitOK
	}

	// remove: every name checked first; one refused, and nothing is removed.
	var take []*asideLV
	var refused []string
	if *older == 0 {
		for _, n := range pos {
			l, why := g.named(n)
			if why == "" {
				why = asideWhy(l)
			}
			switch {
			case why != "":
				refused = append(refused, fmt.Sprintf("%s: %s", n, why))
			case !slices.Contains(take, l):
				take = append(take, l)
			}
		}
	} else {
		now := time.Now()
		for _, l := range g.copies() {
			switch why := asideWhy(l); {
			case why != "":
				fmt.Fprintf(Out, "  kept: %s: %s\n", l.lv, why)
			case l.at.IsZero():
				fmt.Fprintf(Out, "  kept: %s: when it was set aside is not known to this store, so --older-than does not take it; name it to remove it\n", l.lv)
			case now.Sub(l.at) > *older:
				take = append(take, l)
			}
		}
	}
	if len(refused) == 0 && len(take) > 0 {
		// A volume of any tenant must be seen: an identity hidden from a narrower credential
		// would read as one the store does not hold.
		if _, err := c.Objects(cx, "root", "volume"); err != nil {
			refused = append(refused, fmt.Sprintf("this credential does not read the root tenant (%v), so a volume of another tenant would not be seen; run this as root on the node, with the install's own credential", err))
		}
	}
	if len(refused) > 0 {
		for _, r := range refused {
			fmt.Fprintf(Err, "volume aside remove: refused: %s\n", r)
		}
		fmt.Fprintln(Err, "nothing was removed")
		return ExitRejected
	}
	if len(take) == 0 {
		fmt.Fprintf(Out, "no copy set aside on node %s is older than %s; nothing was removed; free room in volume group %s: %s of %s\n", g.node, *older, vg, mib(g.free), mib(g.size))
		return ExitOK
	}
	if *planOnly {
		var room int64
		for _, l := range take {
			fmt.Fprintf(Out, "would remove %s\n", l.describe())
			room += l.size
		}
		fmt.Fprintf(Out, "free room in volume group %s would be %s of %s (now %s)\n", vg, mib(g.free+room), mib(g.size), mib(g.free))
		fmt.Fprintln(Out, "nothing was removed: this is the plan (--plan)")
		return ExitOK
	}
	for i, l := range take {
		if _, err := lvmRun("lvremove", "-y", vg+"/"+l.lv); err != nil {
			fmt.Fprintf(Err, "volume aside remove: %s was not removed: %v\n", l.lv, err)
			if i > 0 {
				fmt.Fprintf(Err, "removed before it: %d of %d named\n", i, len(take))
			}
			return ExitError
		}
		fmt.Fprintf(Out, "removed %s\n", l.describe())
	}
	free, size, err := vgRoom(vg)
	if err != nil {
		return stop("the room free in %s could not be read after the removal: %v", vg, err)
	}
	fmt.Fprintf(Out, "free room in volume group %s now: %s of %s\n", vg, mib(free), mib(size))
	return ExitOK
}

// asideGroup is the node's volume group as lvs and vgs read it.
type asideGroup struct {
	vg, node   string
	free, size int64
	lvs        []*asideLV // every logical volume in the group
}

// asideLV is one logical volume of the group, and for a name with the aside prefix what the
// store holds of its identity.
type asideLV struct {
	vg, lv string
	size   int64
	attr   string // lv_attr
	label  string // the volume's name in its label (nextgen.name=), "" when unlabelled
	id     ident.ID
	idOK   bool
	// From the store: known says it holds an object of that identity; storeErr is a read that
	// failed for another reason than not found.
	known                     bool
	kind, state, tenant, name string
	at                        time.Time // when the store retired it: the node had set it aside
	storeErr                  error
}

func readAside(vg string) (*asideGroup, error) {
	g := &asideGroup{vg: vg}
	var err error
	if g.free, g.size, err = vgRoom(vg); err != nil {
		return nil, err
	}
	out, err := lvmRun("lvs", "--noheadings", "--units", "b", "--nosuffix", "--separator", "|", "-o", "lv_name,lv_size,lv_attr,lv_tags", vg)
	if err != nil {
		return nil, err
	}
	for _, ln := range strings.Split(out, "\n") {
		f := strings.Split(strings.TrimSpace(ln), "|")
		if len(f) < 4 || f[0] == "" {
			continue
		}
		l := &asideLV{vg: vg, lv: f[0], attr: strings.TrimSpace(f[2])}
		l.size, _ = strconv.ParseInt(strings.TrimSpace(f[1]), 10, 64)
		l.label, _, _ = volume.ParseTags(f[3])
		if rest, ok := strings.CutPrefix(l.lv, volume.AsidePrefix); ok {
			l.id, err = ident.Parse(rest)
			l.idOK = err == nil && l.id.String() == rest
		}
		g.lvs = append(g.lvs, l)
	}
	sort.Slice(g.lvs, func(i, j int) bool { return g.lvs[i].lv < g.lvs[j].lv })
	return g, nil
}

// vgRoom is the group's free room and size, in bytes.
func vgRoom(vg string) (free, size int64, err error) {
	out, err := lvmRun("vgs", "--noheadings", "--units", "b", "--nosuffix", "--separator", "|", "-o", "vg_free,vg_size", vg)
	if err != nil {
		return 0, 0, err
	}
	f := strings.Split(strings.TrimSpace(out), "|")
	if len(f) != 2 {
		return 0, 0, fmt.Errorf("vgs printed %q", strings.TrimSpace(out))
	}
	if free, err = strconv.ParseInt(strings.TrimSpace(f[0]), 10, 64); err == nil {
		size, err = strconv.ParseInt(strings.TrimSpace(f[1]), 10, 64)
	}
	return free, size, err
}

// lookup reads what the store holds of the copy's identity: its kind, state, tenant and name,
// and when it was retired (the commit time of its first revision that is retired).
func (l *asideLV) lookup(cx context.Context, c *api.Client) {
	if !l.idOK {
		return
	}
	o, err := c.ObjectByID(cx, l.id.String(), "")
	var se *api.StatusError
	switch {
	case errors.As(err, &se) && se.Code == 404:
		return
	case err != nil:
		l.storeErr = err
		return
	}
	l.known, l.kind, l.state, l.tenant, l.name = true, o.Kind, o.State, o.Tenant, o.Name
	if o.State != "retired" {
		return
	}
	hist, err := c.History(cx, l.id.String())
	if err != nil {
		return
	}
	for _, h := range hist {
		if h.State != "retired" {
			continue
		}
		if ro, err := c.ObjectByID(cx, l.id.String(), h.Index.String()); err == nil && ro.ReadPoint != nil {
			l.at, _ = time.Parse(time.RFC3339Nano, ro.ReadPoint.Time)
		}
		return
	}
}

// asideWhy is "" when l is a copy set aside that may be removed, and otherwise why it is not
// (the rule in VolumeAside's comment).
func asideWhy(l *asideLV) string {
	switch {
	case !strings.HasPrefix(l.lv, volume.AsidePrefix):
		return fmt.Sprintf("it is not a copy set aside: its name does not begin with %s (a live volume's logical volume is %sID, a backup's snapshot ngsnap-ID), and only a copy set aside is removed", volume.AsidePrefix, volume.Prefix)
	case !l.idOK:
		return fmt.Sprintf("it is not a copy set aside: the rest of its name after %s is not a volume's identity", volume.AsidePrefix)
	case len(l.attr) < 6 || l.attr[0] != '-':
		return fmt.Sprintf("LVM says it is not a plain logical volume (attributes %q: a snapshot, the origin of one, or another type), so it is not taken as a copy set aside", l.attr)
	case l.attr[5] == 'o':
		return "it is open: mounted in some namespace, or held by a process"
	case l.storeErr != nil:
		return fmt.Sprintf("the store could not be read for identity %s (%v), and a copy is removed only when the store holds no live volume of its identity", l.id, l.storeErr)
	case l.known && l.kind != "volume":
		return fmt.Sprintf("identity %s is a %s in the store, not a volume", l.id, l.kind)
	case l.known && l.state != "retired":
		how := "is being deleted: its node has not reported it set aside yet"
		if l.state == "live" {
			how = "is live: this copy was set aside by hand, not by a delete, and the volume still names it"
		}
		return fmt.Sprintf("the store holds volume %s of tenant %s (%s), which %s", l.name, l.tenant, l.id, how)
	}
	return ""
}

// named finds the logical volume a name given to remove means: NAME, VG/NAME or /dev/VG/NAME in
// this node's group, or why none is.
func (g *asideGroup) named(n string) (*asideLV, string) {
	lv := strings.TrimPrefix(n, "/dev/")
	if vg, rest, ok := strings.Cut(lv, "/"); ok {
		if vg != g.vg {
			return nil, fmt.Sprintf("it names volume group %s, and this node's is %s", vg, g.vg)
		}
		lv = rest
	}
	for _, l := range g.lvs {
		if l.lv == lv {
			return l, ""
		}
	}
	return nil, fmt.Sprintf("there is no logical volume %s in volume group %s on this node", lv, g.vg)
}

// copies is every logical volume with the aside prefix, the oldest set aside first and those
// whose time is not known last.
func (g *asideGroup) copies() []*asideLV {
	var out []*asideLV
	for _, l := range g.lvs {
		if strings.HasPrefix(l.lv, volume.AsidePrefix) {
			out = append(out, l)
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		a, b := out[i].at, out[j].at
		if a.IsZero() != b.IsZero() {
			return b.IsZero()
		}
		return a.Before(b)
	})
	return out
}

// describe is one copy, as list and remove print it.
func (l *asideLV) describe() string {
	what := ""
	switch {
	case l.known && l.kind == "volume":
		what = fmt.Sprintf("volume %s of tenant %s (%s)", l.name, l.tenant, l.id)
	case l.idOK && l.storeErr == nil:
		what = fmt.Sprintf("identity %s, which this store does not hold (set aside under an earlier store, or by hand)", l.id)
	default:
		what = "not read from the store"
	}
	if l.label != "" {
		what += ", labelled " + l.label
	}
	when := "when set aside: not known to this store"
	if !l.at.IsZero() {
		when = fmt.Sprintf("set aside %s (%s ago)", l.at.UTC().Format(time.RFC3339), time.Since(l.at).Round(time.Second))
	}
	return fmt.Sprintf("%s/%s: %s; %s; %s", l.vg, l.lv, mib(l.size), what, when)
}

func (g *asideGroup) print() {
	cs := g.copies()
	if len(cs) == 0 {
		fmt.Fprintf(Out, "no copy set aside on node %s, in volume group %s\n", g.node, g.vg)
	} else {
		var all int64
		for _, l := range cs {
			all += l.size
		}
		fmt.Fprintf(Out, "copies set aside on node %s, in volume group %s, oldest first: %d, %s in all\n", g.node, g.vg, len(cs), mib(all))
		for _, l := range cs {
			fmt.Fprintf(Out, "  %s\n", l.describe())
			if why := asideWhy(l); why != "" {
				fmt.Fprintf(Out, "    not removed by volume aside remove: %s\n", why)
			}
		}
	}
	fmt.Fprintf(Out, "free room in volume group %s: %s of %s\n", g.vg, mib(g.free), mib(g.size))
	if len(cs) > 0 {
		fmt.Fprintln(Out, "nothing removes a copy set aside by itself: `nextgen volume aside remove NAME` removes one, `--older-than 24h` those set aside longer ago, and `--plan` first prints what would go")
	}
}

// mib is a size in whole MiB, as the agent's own words give room.
func mib(n int64) string { return strconv.FormatInt(n>>20, 10) + " MiB" }

// lvmRun runs an LVM command and returns its output, or an error with its first line of stderr.
func lvmRun(name string, args ...string) (string, error) {
	var out, errb bytes.Buffer
	cmd := exec.Command(name, args...)
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(errb.String())
		if i := strings.IndexByte(msg, '\n'); i >= 0 {
			msg = msg[:i]
		}
		if msg == "" {
			msg = err.Error()
		}
		return out.String(), fmt.Errorf("%s: %s", name, msg)
	}
	return out.String(), nil
}
