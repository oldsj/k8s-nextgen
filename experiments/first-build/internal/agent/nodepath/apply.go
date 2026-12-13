package nodepath

// Apply, Show and Remove, with plain `ip`, `wg` and `nft` commands, as the agent drives `ip` and
// `nft` (internal/agent/netns). Checked against iproute2 6.1.0, wireguard-tools 1.0.20210914
// and nftables 1.0.9 on Linux 6.8.
//
// Apply reads what is there and changes only what differs, so a second apply of the same
// description runs no command that touches the device, a peer, a route or the table. The rules
// go first: a tighter rule is in place before anything else changes, and a looser one passes
// nothing until the peer and the route are there. Nothing is kept running: the device, its peers,
// the routes and the table are the kernel's, and stay when the process that applied them exits.

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// AppliedFile records the last apply: the description, its ruleset's hash, and the table as nft
// listed it right after. It lets apply tell an unchanged table, and show name the peers.
const AppliedFile = "path.applied.json"

type applied struct {
	Description *Description `json:"description"`
	Hash        string       `json:"hash"`
	Listing     string       `json:"listing"`
}

// step is one change: what it does, in words, and the command that does it.
type step struct {
	what string
	cmd  []string
	in   string // the command's input, for nft -f -
}

type livePeer struct {
	allowed   []netip.Prefix
	endpoint  string
	keepalive string // wg's persistent keepalive in seconds, or "off"
}

// Keepalive is every peer's persistent keepalive, in seconds. The kernel sends one at once when
// it is set on a running device, and to each such peer when the device comes up, so a node that
// adds a peer again, or makes its device again, starts a handshake at once. Without it the other
// node keeps sending on a session this node no longer has, and nothing crosses until that node's
// own timers start a handshake. It costs one empty packet each way per idle peer per period.
const Keepalive = 25

// live is what is on the machine now.
type live struct {
	device  bool
	mtu     int
	up      bool
	pub     string
	port    int
	peers   map[string]livePeer
	routes  map[netip.Addr]string // a route's address, to its source
	other   []string              // routes on the device that are not a /128 with a source
	listing string                // nft -s list table; "": no table
}

func readLive() (*live, error) {
	l := &live{peers: map[string]livePeer{}, routes: map[netip.Addr]string{}}
	sys := "/sys/class/net/" + Device
	if _, err := os.Stat(sys); err != nil {
		l.listing = listing()
		return l, nil
	}
	l.device = true
	if b, err := os.ReadFile(sys + "/mtu"); err == nil {
		l.mtu, _ = strconv.Atoi(strings.TrimSpace(string(b)))
	}
	if b, err := os.ReadFile(sys + "/flags"); err == nil {
		f, _ := strconv.ParseUint(strings.TrimPrefix(strings.TrimSpace(string(b)), "0x"), 16, 32)
		l.up = f&1 == 1
	}
	out, err := run("", "wg", "show", Device, "public-key")
	if err != nil {
		return nil, err
	}
	if s := strings.TrimSpace(out); s != "(none)" {
		l.pub = s
	}
	if out, err = run("", "wg", "show", Device, "listen-port"); err != nil {
		return nil, err
	}
	l.port, _ = strconv.Atoi(strings.TrimSpace(out))
	if out, err = run("", "wg", "show", Device, "allowed-ips"); err != nil {
		return nil, err
	}
	for _, line := range lines(out) {
		k, v, _ := strings.Cut(line, "\t")
		p := l.peers[k]
		for _, s := range strings.Fields(v) {
			if a, err := netip.ParsePrefix(s); err == nil {
				p.allowed = append(p.allowed, a)
			}
		}
		sort.Slice(p.allowed, func(i, j int) bool { return p.allowed[i].Addr().Less(p.allowed[j].Addr()) })
		l.peers[k] = p
	}
	if out, err = run("", "wg", "show", Device, "endpoints"); err != nil {
		return nil, err
	}
	for _, line := range lines(out) {
		k, v, _ := strings.Cut(line, "\t")
		p := l.peers[k]
		if v != "(none)" {
			p.endpoint = v
		}
		l.peers[k] = p
	}
	if out, err = run("", "wg", "show", Device, "persistent-keepalive"); err != nil {
		return nil, err
	}
	for _, line := range lines(out) {
		k, v, _ := strings.Cut(line, "\t")
		p := l.peers[k]
		p.keepalive = strings.TrimSpace(v)
		l.peers[k] = p
	}
	if out, err = run("", "ip", "-6", "route", "show", "table", "main", "dev", Device); err != nil {
		return nil, err
	}
	for _, line := range lines(out) {
		f := strings.Fields(line)
		a, err := netip.ParseAddr(f[0])
		src := ""
		for i := 0; i+1 < len(f); i++ {
			if f[i] == "src" {
				src = f[i+1]
			}
		}
		if err != nil || src == "" {
			l.other = append(l.other, f[0])
			continue
		}
		l.routes[a] = src
	}
	l.listing = listing()
	return l, nil
}

// listing is the table as nft lists it with no counter values, or "" when there is none.
func listing() string {
	out, err := run("", "nft", "-s", "list", "table", "inet", Table)
	if err != nil {
		return ""
	}
	return out
}

func readApplied(dir string) *applied {
	b, err := os.ReadFile(filepath.Join(dir, AppliedFile))
	if err != nil {
		return nil
	}
	var a applied
	if json.Unmarshal(b, &a) != nil {
		return nil
	}
	return &a
}

// plan lists the steps that make the machine what d describes, given what is there.
func plan(d *Description, dir, pub string, l *live, last *applied) []step {
	var s []step
	add := func(what string, cmd ...string) { s = append(s, step{what: what, cmd: cmd}) }
	rs := Ruleset(d)
	if l.listing == "" || last == nil || last.Hash != RulesetHash(rs) || last.Listing != l.listing {
		why := "loaded"
		switch {
		case l.listing == "":
			why = "made"
		case last != nil && last.Hash == RulesetHash(rs):
			why = "loaded again: the table is not as the last apply left it"
		}
		s = append(s, step{what: fmt.Sprintf("rules: table inet %s %s (%d calls, %d callers, %d node calls)",
			Table, why, nCalls(d), nCallers(d), len(d.NodeCalls)), cmd: []string{"nft", "-f", "-"}, in: rs})
	}
	if !l.device {
		add("device "+Device+" made", "ip", "link", "add", Device, "type", "wireguard")
	}
	if l.mtu != d.mtu() {
		add(fmt.Sprintf("device mtu %d", d.mtu()), "ip", "link", "set", Device, "mtu", fmt.Sprint(d.mtu()))
	}
	if l.pub != pub {
		add("device key set from "+KeyPath(dir), "wg", "set", Device, "private-key", KeyPath(dir))
	}
	if l.port != d.ListenPort {
		add(fmt.Sprintf("device listen port %d", d.ListenPort), "wg", "set", Device, "listen-port", fmt.Sprint(d.ListenPort))
	}
	want := map[string]bool{}
	for i := range d.Peers {
		want[d.Peers[i].PublicKey] = true
	}
	var gone []string
	for k := range l.peers {
		if !want[k] {
			gone = append(gone, k)
		}
	}
	sort.Strings(gone)
	for _, k := range gone {
		add("peer "+peerName(last, k)+" removed", "wg", "set", Device, "peer", k, "remove")
	}
	for i := range d.Peers {
		pe := &d.Peers[i]
		lp, ok := l.peers[pe.PublicKey]
		arg := allowedArg(d, pe)
		if ok && lp.endpoint == pe.Endpoint.String() && joinPrefixes(lp.allowed) == arg && lp.keepalive == fmt.Sprint(Keepalive) {
			continue
		}
		what := "peer " + pe.Name + " added"
		if ok {
			what = "peer " + pe.Name + " changed"
		}
		add(fmt.Sprintf("%s: endpoint %s, allowed %s", what, pe.Endpoint, strings.ReplaceAll(arg, ",", " ")),
			"wg", "set", Device, "peer", pe.PublicKey, "endpoint", pe.Endpoint.String(), "allowed-ips", arg,
			"persistent-keepalive", fmt.Sprint(Keepalive))
	}
	if !l.up {
		add("device up", "ip", "link", "set", Device, "up")
	}
	wantR := map[netip.Addr]bool{}
	for _, a := range d.Routes() {
		wantR[a] = true
	}
	var extra []netip.Addr
	for a, src := range l.routes {
		if !wantR[a] || src != d.Node.String() {
			extra = append(extra, a)
		}
	}
	sort.Slice(extra, func(i, j int) bool { return extra[i].Less(extra[j]) })
	for _, a := range extra {
		add("route "+a.String()+" removed", "ip", "-6", "route", "del", a.String()+"/128", "dev", Device)
	}
	for _, o := range l.other {
		if o != "fe80::/64" {
			add("route "+o+" removed", "ip", "-6", "route", "del", o, "dev", Device)
		}
	}
	for _, a := range d.Routes() {
		if src, ok := l.routes[a]; ok && src == d.Node.String() {
			continue
		}
		add("route "+a.String()+" via the device, from "+d.Node.String(),
			"ip", "-6", "route", "replace", a.String()+"/128", "dev", Device, "src", d.Node.String(), "proto", "static")
	}
	return s
}

// Apply makes the machine's half of the path what d describes, and returns what it changed, in
// words: nothing when it was already so. dir holds the key file and the record of the apply.
func Apply(d *Description, dir string) ([]string, error) {
	if err := d.Check(); err != nil {
		return nil, err
	}
	if !localAddr(d.Node) {
		return nil, fmt.Errorf("this node's address %s is on no interface of this machine: the agent puts it on nextgen0 when it is welcomed; nothing was changed", d.Node)
	}
	pub, made, err := EnsureKey(dir)
	if err != nil {
		return nil, err
	}
	for _, pe := range d.Peers {
		if pe.PublicKey == pub {
			return nil, fmt.Errorf("peer %s has this node's own public key; nothing was changed", pe.Name)
		}
	}
	var did []string
	if made {
		did = append(did, "key file "+KeyPath(dir)+" made, mode 0600")
	}
	l, err := readLive()
	if err != nil {
		return did, err
	}
	last := readApplied(dir)
	for _, st := range plan(d, dir, pub, l, last) {
		if _, err := run(st.in, st.cmd[0], st.cmd[1:]...); err != nil {
			return did, fmt.Errorf("%s: %v", st.what, err)
		}
		did = append(did, st.what)
	}
	rs := Ruleset(d)
	rec := applied{Description: d, Hash: RulesetHash(rs), Listing: listing()}
	if last == nil || last.Hash != rec.Hash || last.Listing != rec.Listing || !sameDescription(last.Description, d) {
		b, _ := json.MarshalIndent(rec, "", "  ")
		if err := writeFile(filepath.Join(dir, AppliedFile), append(b, '\n')); err != nil {
			return did, err
		}
	}
	return did, nil
}

// Differences lists what an apply of the last applied description would change now, in words.
func Differences(dir string) ([]string, error) {
	last := readApplied(dir)
	if last == nil || last.Description == nil {
		return nil, errors.New("no apply recorded in " + dir)
	}
	pub, err := LoadKey(dir)
	if err != nil {
		return nil, err
	}
	l, err := readLive()
	if err != nil {
		return nil, err
	}
	var out []string
	for _, st := range plan(last.Description, dir, pub, l, last) {
		out = append(out, st.what)
	}
	return out, nil
}

// Remove takes the device, its peers, its routes and the table away, and the record of the last
// apply. The key file stays; it returns what it removed and what it kept. With dir "" it takes
// only what is the kernel's: agent clean has no state directory.
func Remove(dir string) (removed, kept []string, err error) {
	if _, err := os.Stat("/sys/class/net/" + Device); err == nil {
		if _, err := run("", "ip", "link", "del", Device); err != nil {
			return removed, kept, err
		}
		removed = append(removed, "device "+Device+", with its peers and routes")
	}
	if listing() != "" {
		if _, err := run("", "nft", "delete", "table", "inet", Table); err != nil {
			return removed, kept, err
		}
		removed = append(removed, "rules: table inet "+Table)
	}
	if dir == "" {
		return removed, kept, nil
	}
	if err := os.Remove(filepath.Join(dir, AppliedFile)); err == nil {
		removed = append(removed, filepath.Join(dir, AppliedFile))
	}
	if _, err := os.Stat(KeyPath(dir)); err == nil {
		kept = append(kept, KeyPath(dir)+": the node's WireGuard key, kept so that its public half stays what the peers know; delete it and the next apply makes a new one")
	}
	return removed, kept, nil
}

// Show describes the path as it is: the device, each peer, the routes, the table's sets and its
// counters, WireGuard's count of refused sources, and whether it is as the last apply left it.
func Show(dir string) (string, error) {
	var b strings.Builder
	last := readApplied(dir)
	if pub, err := LoadKey(dir); err == nil {
		fmt.Fprintf(&b, "key file %s, mode 0600, public key %s\n", KeyPath(dir), pub)
	} else if errors.Is(err, os.ErrNotExist) {
		fmt.Fprintf(&b, "key file %s: none\n", KeyPath(dir))
	} else {
		fmt.Fprintf(&b, "key file: %v\n", err)
	}
	l, err := readLive()
	if err != nil {
		return b.String(), err
	}
	if !l.device {
		b.WriteString("device " + Device + ": none\n")
	} else {
		state := "down"
		if l.up {
			state = "up"
		}
		fmt.Fprintf(&b, "device %s: %s, mtu %d, listen port %d, public key %s\n", Device, state, l.mtu, l.port, l.pub)
		var keys []string
		for k := range l.peers {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		hs, _ := run("", "wg", "show", Device, "latest-handshakes")
		tr, _ := run("", "wg", "show", Device, "transfer")
		for _, k := range keys {
			p := l.peers[k]
			fmt.Fprintf(&b, "peer %s (%s): endpoint %s, allowed %s, latest handshake %s, received/sent %s\n",
				peerName(last, k), k, orNone(p.endpoint), orNone(strings.ReplaceAll(joinPrefixes(p.allowed), ",", " ")),
				field(hs, k), strings.ReplaceAll(field(tr, k), "\t", "/"))
		}
		var rs []netip.Addr
		for a := range l.routes {
			rs = append(rs, a)
		}
		sort.Slice(rs, func(i, j int) bool { return rs[i].Less(rs[j]) })
		for _, a := range rs {
			fmt.Fprintf(&b, "route %s dev %s src %s\n", a, Device, l.routes[a])
		}
		fmt.Fprintf(&b, "wireguard: packets with a source not allowed from their peer (rx_frame_errors) %s\n", stat("rx_frame_errors"))
	}
	if l.listing == "" {
		b.WriteString("rules: table inet " + Table + ": none\n")
	} else {
		full, _ := run("", "nft", "list", "table", "inet", Table)
		fmt.Fprintf(&b, "rules: table inet %s: %d calls, %d callers, %d node calls\n", Table,
			elements(full, "calls"), elements(full, "callers"), elements(full, "nodecalls"))
		for _, c := range Counters {
			fmt.Fprintf(&b, "counter %s %s: %s\n", c, counterOf(full, c), CounterMeaning[c])
		}
	}
	if last != nil && last.Description != nil {
		if diff, err := Differences(dir); err != nil {
			fmt.Fprintf(&b, "as applied: unknown: %v\n", err)
		} else if len(diff) == 0 {
			b.WriteString("as applied: yes\n")
		} else {
			b.WriteString("as applied: no; an apply would change:\n")
			for _, d := range diff {
				b.WriteString("  " + d + "\n")
			}
		}
	}
	return b.String(), nil
}

// Counter reads one of the table's named counters: its packets, or -1 when there is none.
func Counter(name string) int64 {
	full, err := run("", "nft", "list", "table", "inet", Table)
	if err != nil {
		return -1
	}
	n, err := strconv.ParseInt(strings.Fields(counterOf(full, name) + " -1")[0], 10, 64)
	if err != nil {
		return -1
	}
	return n
}

var counterRE = regexp.MustCompile(`counter (\w+) \{\s*packets (\d+) bytes (\d+)`)

// counterOf is "N packets, M bytes" for a named counter in a listing.
func counterOf(listing, name string) string {
	for _, m := range counterRE.FindAllStringSubmatch(listing, -1) {
		if m[1] == name {
			return m[2] + " packets, " + m[3] + " bytes"
		}
	}
	return "none"
}

// elements counts a set's elements in a listing.
func elements(listing, set string) int {
	i := strings.Index(listing, "set "+set+" {")
	if i < 0 {
		return 0
	}
	rest := listing[i:]
	end := strings.Index(rest, "}")
	if end < 0 {
		return 0
	}
	body := rest[:end]
	j := strings.Index(body, "elements = {")
	if j < 0 {
		return 0
	}
	return strings.Count(body[j:], ",") + 1
}

func stat(name string) string {
	b, err := os.ReadFile("/sys/class/net/" + Device + "/statistics/" + name)
	if err != nil {
		return "none"
	}
	return strings.TrimSpace(string(b))
}

func field(out, key string) string {
	for _, line := range lines(out) {
		if k, v, ok := strings.Cut(line, "\t"); ok && k == key {
			return v
		}
	}
	return "none"
}

func peerName(last *applied, key string) string {
	if last != nil && last.Description != nil {
		for _, pe := range last.Description.Peers {
			if pe.PublicKey == key {
				return pe.Name
			}
		}
	}
	return "(not in the last description)"
}

func nCalls(d *Description) (n int) {
	for _, in := range d.Instances {
		n += len(in.Calls)
	}
	return n
}

func nCallers(d *Description) (n int) {
	for _, in := range d.Instances {
		n += len(in.Callers)
	}
	return n
}

func joinPrefixes(ps []netip.Prefix) string {
	var s []string
	for _, p := range ps {
		s = append(s, p.String())
	}
	return strings.Join(s, ",")
}

func sameDescription(a, b *Description) bool {
	x, _ := json.Marshal(a)
	y, _ := json.Marshal(b)
	return bytes.Equal(x, y)
}

func orNone(s string) string {
	if s == "" {
		return "(none)"
	}
	return s
}

// localAddr reports whether a is on an interface of this machine.
func localAddr(a netip.Addr) bool {
	out, err := run("", "ip", "-6", "-o", "addr", "show", "to", a.String()+"/128")
	return err == nil && strings.TrimSpace(out) != ""
}

func lines(s string) []string {
	var out []string
	for _, l := range strings.Split(s, "\n") {
		if strings.TrimSpace(l) != "" {
			out = append(out, l)
		}
	}
	return out
}

func writeFile(p string, b []byte) error {
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

// run runs a command with an empty environment but PATH, so nothing of the caller's environment
// reaches ip, wg or nft. Its output is returned, never printed.
func run(stdin, name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	cmd.Env = []string{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	var out, errb bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		return out.String(), fmt.Errorf("%s %s: %v: %s", name, strings.Join(args, " "), err, strings.TrimSpace(errb.String()))
	}
	return out.String(), nil
}
