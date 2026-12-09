package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"go.etcd.io/raft/v3"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
	"github.com/oldsj/k8s-nextgen/internal/timing"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

const restoreUsage = "restore --from BACKUP --secret-key FILE --dir D [--tokens F] [--secret-key-to F] [--replace] [--node-lost NAME]... [--node-kept NAME]..."

// runRestore puts a control plane back from one backup made by scripts/home-trial/backup.sh
// (plans/home-trial.md, "Build log: restore as a command"). The server must not be running.
//
// Before anything is put in place it copies the backup beside the store's directory, checks
// every copied file against the MANIFEST, checks the log, opens the sealed secrets with the
// key, starts the store on a second copy and opens every secret version the store names, and
// reads the token file. Any failure ends it there with nothing put in place.
//
// Then, in this order: the root key (when --secret-key-to names where the server reads it),
// the token file, and last the store's directory, by one rename. What was there before is
// kept beside each, named *.replaced-<time>, never removed. The store's directory carries a
// marker with the time and the backup's last revision.
func runRestore(args []string) int {
	fs := flag.NewFlagSet("restore", flag.ContinueOnError)
	from := fs.String("from", "", "one backup: a nextgen-<time> directory made by backup.sh")
	key := fs.String("secret-key", "", "the secrets root key, as the owner holds it")
	keyTo := fs.String("secret-key-to", "", "where the server reads its key: the key is put there (default: --secret-key stays where it is)")
	dir := fs.String("dir", "", "the store's directory, as the server's --dir")
	tokens := fs.String("tokens", "", "the token file, as the server's --tokens (default DIR/tokens)")
	replace := fs.Bool("replace", false, "replace a store, token file or key already there; each is kept beside it as *.replaced-<time>")
	var lost, kept []string
	fs.Func("node-lost", "a node whose machine is gone: its recorded session ends at the restore (repeatable)", func(s string) error {
		lost = append(lost, s)
		return nil
	})
	fs.Func("node-kept", "a node whose agent still runs or may come back: a new agent under its name waits for it (repeatable)", func(s string) error {
		kept = append(kept, s)
		return nil
	})
	if pos, err := cli.Parse(fs, args); err != nil || len(pos) != 0 || *from == "" || *key == "" || *dir == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen", restoreUsage)
		return exitError
	}
	if err := doRestore(*from, *key, *keyTo, *dir, *tokens, *replace, lost, kept); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen restore:", err)
		return exitError
	}
	return exitOK
}

// nothing ends a refusal made before anything was put in place.
const nothing = " (nothing was changed)"

func doRestore(from, key, keyTo, dir, tokens string, replace bool, lost, kept []string) error {
	say := func(format string, a ...any) { fmt.Printf(format+"\n", a...) }
	abs := func(p string) string {
		if a, err := filepath.Abs(p); err == nil {
			return a
		}
		return p
	}
	from, key, dir = abs(from), abs(key), abs(dir)
	if tokens == "" {
		tokens = filepath.Join(dir, "tokens")
	}
	tokens = abs(tokens)
	keyDst := key
	if keyTo != "" {
		keyDst = abs(keyTo)
	}
	inside := func(p, d string) bool { return p == d || strings.HasPrefix(p, d+string(filepath.Separator)) }
	real := func(p string) string {
		if r, err := filepath.EvalSymlinks(p); err == nil {
			return r
		}
		return p
	}
	if inside(real(key), real(from)) {
		return fmt.Errorf("the key %s is inside the backup %s: a backup must not hold its key%s", key, from, nothing)
	}
	if inside(real(dir), real(from)) || inside(real(from), real(dir)) {
		return fmt.Errorf("the backup %s and the store's directory %s are one inside the other%s", from, dir, nothing)
	}
	if inside(keyDst, dir) {
		return fmt.Errorf("the key would be kept at %s, inside the store's directory %s, where the next backup would copy it: keep it apart%s", keyDst, dir, nothing)
	}
	m, err := restore.ReadManifest(from)
	if err != nil {
		return fmt.Errorf("%v%s", err, nothing)
	}
	if len(m.Under("server/snap/")) == 0 || m.Files["tokens"] == "" {
		return fmt.Errorf("the backup %s names no snapshot or no token file in its MANIFEST: not a whole backup%s", from, nothing)
	}
	if kfi, err := os.Lstat(key); err != nil || !kfi.Mode().IsRegular() {
		return fmt.Errorf("--secret-key %s is not a regular file: give the root key's own file%s", key, nothing)
	}

	// What is there now. A running server is refused whatever was asked.
	if restore.InUse(dir) {
		return fmt.Errorf("a server is running on %s: stop it first (on a machine set up by install.sh: systemctl stop nextgen-agent nextgen-gateway nextgen-server)%s", dir, nothing)
	}
	stamp := time.Now().UTC().Format("20060102T150405Z")
	var would []string
	holds := restore.Holds(dir)
	if len(holds) > 0 {
		would = append(would, fmt.Sprintf("the store's directory %s, which holds %s; kept as %s.replaced-%s", dir, strings.Join(holds, "; "), dir, stamp))
	}
	tokOld := false
	if _, err := os.Lstat(tokens); err == nil && !inside(tokens, dir) && !restore.SameFile(tokens, filepath.Join(from, "tokens")) {
		tokOld = true
		line := fmt.Sprintf("the token file %s", tokens)
		if t, err := authz.LoadTokens(tokens); err == nil {
			line += fmt.Sprintf(", which holds %s: every token in it stops working", tokenNames(t.Lines()))
		}
		would = append(would, line+fmt.Sprintf("; kept as %s.replaced-%s", tokens, stamp))
	}
	keyOld := false
	if _, err := os.Lstat(keyDst); err == nil && keyDst != key && !restore.SameFile(keyDst, key) {
		keyOld = true
		would = append(would, fmt.Sprintf("the root key %s, a different key: whatever it sealed can be read only with it; kept as %s.replaced-%s", keyDst, keyDst, stamp))
	}
	if len(would) > 0 && !replace {
		return fmt.Errorf("this restore would replace:\n  %s\ngive --replace to go on; each is kept beside the new one, never removed%s", strings.Join(would, "\n  "), nothing)
	}

	// The copies, beside the store's directory so the last step is one rename.
	parent := filepath.Dir(dir)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return fmt.Errorf("%v%s", err, nothing)
	}
	scratch := filepath.Join(parent, fmt.Sprintf(".%s.restore-%d", filepath.Base(dir), os.Getpid()))
	if err := os.Mkdir(scratch, 0o700); err != nil {
		return fmt.Errorf("%v%s", err, nothing)
	}
	defer func() {
		// The scratch directory is this command's own: two copies of the backup and one of
		// the key. It goes whether the restore ended well or not.
		if err := os.RemoveAll(scratch); err != nil {
			fmt.Fprintf(os.Stderr, "nextgen restore: %s is left behind and holds a copy of the root key: remove it (%v)\n", scratch, err)
		}
	}()
	fail := func(format string, a ...any) error { return fmt.Errorf(format+nothing, a...) }

	newDir, check := filepath.Join(scratch, "server"), filepath.Join(scratch, "check")
	n, err := restore.CopyTree(from, m, "server/", newDir)
	if err != nil {
		return fail("%v", err)
	}
	if _, err := restore.CopyTree(from, m, "server/", check); err != nil {
		return fail("%v", err)
	}
	newTok := filepath.Join(scratch, "tokens")
	if err := restore.CopyVerified(from, m, "tokens", newTok); err != nil {
		return fail("%v", err)
	}
	say("1. the backup %s, made %s: %d files of the store and the token file copied and checked against its MANIFEST", filepath.Base(from), m.Made, n)

	toks, err := authz.LoadTokens(newTok)
	if err != nil {
		return fail("the backup's token file does not read: %v", err)
	}
	if _, err := raftlog.Verify(check); err != nil {
		return fail("the backup's log does not verify: %v", err)
	}

	// The key, as this user's own file, so the same checks as the server's apply to the copy.
	kb, err := os.ReadFile(key)
	if err != nil {
		return fail("%v", err)
	}
	newKey := filepath.Join(scratch, "key")
	werr := os.WriteFile(newKey, kb, 0o600)
	clear(kb)
	if werr != nil {
		return fail("%v", werr)
	}
	sealed := slices.Contains(m.Under("server/"), secrets.FileName)
	var prov *secrets.File
	if sealed {
		if prov, err = secrets.Open(check, newKey); err != nil {
			return fail("%s", strings.TrimSuffix(strings.ReplaceAll(err.Error(), newKey, key), nothing))
		}
	}

	// The store, on the second copy: what it names, and every secret value opened.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	// The store rebuilds its database from the backup's snapshot and log, as after a crash;
	// raft's own lines about that copy's election are not the owner's concern.
	raft.SetLogger(&raft.DefaultLogger{Logger: log.New(io.Discard, "", 0)})
	say("   reading the store on a copy that is thrown away (it rebuilds its database from the backup's log):")
	s, err := store.Open(check, store.Options{})
	if err != nil {
		return fail("the backup's store does not open: %v", err)
	}
	facts, err := readRestored(ctx, s, prov, m.LogLast)
	s.Close()
	if err != nil {
		return fail("the backup's store does not read: %v", err)
	}
	if len(facts.bad) > 0 {
		var lines []string
		for _, b := range facts.bad {
			why := "does not open with this key"
			if b.Missing {
				why = "is missing from the backup's sealed file"
			}
			lines = append(lines, fmt.Sprintf("secret %s version %d in %s %s", b.Name, b.Version, b.Tenant, why))
		}
		return fail("%d secret versions the store names cannot be read:\n  %s\n%d others open. Use a backup whose sealed file and store were taken together, and the key they were sealed under", len(lines), strings.Join(lines, "\n  "), facts.opened)
	}
	if !sealed && facts.opened == 0 {
		say("2. the store reads; its last revision is index %s; it names no secret version, and the backup holds no sealed file", facts.index)
	} else {
		say("2. the store reads; its last revision is index %s; the key opens the sealed file and every one of the %d secret versions the store names", facts.index, facts.opened)
	}

	// Each recorded node is the owner's to speak for: only they know whether its machine is gone.
	var unsaid, unknown []string
	for _, nd := range facts.nodes {
		if !slices.Contains(lost, nd.name) && !slices.Contains(kept, nd.name) {
			unsaid = append(unsaid, nd.name)
		}
		if slices.Contains(lost, nd.name) && slices.Contains(kept, nd.name) {
			return fail("node %s is given as both lost and kept", nd.name)
		}
	}
	for _, x := range append(slices.Clone(lost), kept...) {
		if !slices.ContainsFunc(facts.nodes, func(nd restoredNode) bool { return nd.name == x }) {
			unknown = append(unknown, x)
		}
	}
	if len(unknown) > 0 {
		return fail("the backup records no node named %s; its nodes: %s", strings.Join(unknown, ", "), nodeNames(facts.nodes))
	}
	if len(unsaid) > 0 {
		grace := timing.Real().Grace()
		return fail("the backup records a session for %s. Say for each which holds:\n"+
			"  --node-lost NAME  its machine is gone, or its agent's directory is: the recorded session ends at the restore, and a new agent with the node's token takes the name at once. If the old agent does still run, two agents act under one name until the old one next connects and is told to stop\n"+
			"  --node-kept NAME  its agent still runs or may come back: it reconnects as itself, and a new agent under the name waits %.0f s for it",
			nodeNames2(unsaid), grace.Seconds())
	}
	slices.Sort(lost)

	// Into place: the key, the token file, then the store by one rename.
	mk := restore.Marker{At: time.Now().UTC().Truncate(time.Millisecond), Backup: filepath.Base(from), Made: m.Made,
		SnapshotIndex: m.SnapshotIndex, LogLast: m.LogLast, Index: facts.index, NodesLost: lost}
	if mk.NodesLost == nil {
		mk.NodesLost = []string{}
	}
	if err := restore.WriteMarker(newDir, mk); err != nil {
		return fail("%v", err)
	}
	if err := restore.SyncDir(newDir); err != nil {
		return fail("%v", err)
	}
	var done []string
	half := func(err error) error {
		if len(done) == 0 {
			return fail("%v", err)
		}
		return fmt.Errorf("%v\nput in place before this: %s. The store's directory %s was not changed. Run the same command again with --replace", err, strings.Join(done, "; "), dir)
	}
	if keyDst != key {
		aside := ""
		if keyOld {
			aside = keyDst + ".replaced-" + stamp
		}
		if !restore.SameFile(keyDst, key) {
			if err := restore.PlaceFile(newKey, keyDst, keyDst+".replaced-"+stamp); err != nil {
				return half(err)
			}
			done = append(done, "the root key at "+keyDst+asideNote(aside))
		} else if err := ownKey(keyDst); err != nil {
			return half(err)
		}
	} else if err := ownKey(key); err != nil {
		return half(err)
	}
	if !inside(tokens, dir) {
		aside := ""
		if tokOld {
			aside = tokens + ".replaced-" + stamp
		}
		if !restore.SameFile(tokens, newTok) {
			if err := restore.PlaceFile(newTok, tokens, tokens+".replaced-"+stamp); err != nil {
				return half(err)
			}
		}
		done = append(done, "the token file at "+tokens+asideNote(aside))
	} else {
		// The server's default: the token file inside the store's directory.
		rel, _ := filepath.Rel(dir, tokens)
		if err := restore.PlaceFile(newTok, filepath.Join(newDir, rel), ""); err != nil {
			return half(err)
		}
	}
	aside := ""
	if len(holds) > 0 || dirExists(dir) {
		if len(holds) > 0 {
			aside = dir + ".replaced-" + stamp
			if err := os.Rename(dir, aside); err != nil {
				return half(err)
			}
		} else if err := os.Remove(dir); err != nil { // an empty directory
			return half(err)
		}
	}
	if err := os.Rename(newDir, dir); err != nil {
		if aside != "" {
			if back := os.Rename(aside, dir); back == nil {
				aside = ""
			}
		}
		if aside != "" {
			err = fmt.Errorf("%v; the store that was there is at %s", err, aside)
		}
		return half(err)
	}
	if err := restore.SyncDir(parent); err != nil {
		return fmt.Errorf("the store is in place at %s, but its directory's parent did not sync: %v", dir, err)
	}
	say("3. in place: the store at %s%s; the token file at %s; the root key at %s. Each is owned by user %d, readable by that user only",
		dir, asideNote(aside), tokens, keyDst, os.Geteuid())
	for _, d := range done {
		if strings.Contains(d, "kept as") {
			say("   %s", d)
		}
	}
	say("   marked restored at %s from backup %s, whose last revision is index %s", mk.At.Format(time.RFC3339), mk.Backup, mk.Index)
	say("")
	say("RESTORED. Start the server as the user that ran this command:")
	say("  nextgen server --dir %s --tokens %s --secret-key %s [the flags it ran with]", dir, tokens, keyDst)
	say("")
	say("What this backup does not hold, and what to do for each:")
	say("- Tokens. The token file holds hashes only, for %s. A token you still hold works as before. A token that lived only on the lost machine is gone: make a new one, which the running server sees within a second.", tokenNames(toks.Lines()))
	for _, l := range toks.Lines() {
		switch l.Type {
		case "person":
			say("    nextgen token add --file %s --person %s --role %s", tokens, l.Name, strings.Join(l.Roles, " --role "))
		case "agent":
			say("    nextgen token add --file %s --person %s --agent %s --role %s", tokens, l.Person, l.Name, strings.Join(l.Roles, " --role "))
		case "node":
			say("    nextgen token add --file %s --node %s   # then give it to that node's agent (install.sh keeps it in /etc/nextgen/agent.env)", tokens, l.Name)
		}
	}
	say("  A token made on this machine since the backup (a fresh install's owner and node tokens) is not in the restored file, and is refused with A0100.")
	say("- The server's flags. They are not in the store or the backup: start the server with the flags it ran with, such as --listen and --dns-authority. install.sh keeps them in /etc/nextgen/server.env (NEXTGEN_SERVER_FLAGS), which is not backed up.")
	say("- The backup's own settings: where backups go and how many are kept (install.sh keeps them in /etc/nextgen/backup.env). Set them again, or no backup is taken from now on.")
	say("- The nodes' sessions.")
	for _, nd := range facts.nodes {
		if slices.Contains(lost, nd.name) {
			say("    node %s: lost, as you said. Its recorded session (incarnation %s) ended at the restore; the first agent with the node's token takes the name, as a new incarnation.", nd.name, nd.incarnation)
		} else {
			say("    node %s: kept, as you said. Its agent (incarnation %s) reconnects as itself; another agent under the name waits %.0f s for it.", nd.name, nd.incarnation, timing.Real().Grace().Seconds())
		}
	}
	if len(facts.nodes) == 0 {
		say("    the backup records none.")
	}
	say("- Volume data. A volume's data lives on its node and is in no control-plane backup; the workload's own dumps stand for it. Until a node reports, nothing is known of these volumes:")
	for _, v := range facts.volumes {
		say("    %s", v)
	}
	if len(facts.volumes) == 0 {
		say("    the backup records none.")
	}
	say("  A volume its node reports missing is not made again empty by itself (R0112 on its workload). Put its data back from a dump, or give it up:")
	say("    nextgen volume replace NAME --empty --tenant TENANT")
	say("- Everything observed. What nodes reported before the restore is not evidence now: `nextgen view workload` and `nextgen node` say \"not known since the restore\" until each node reports again.")
	say("- Changes committed after this backup was made (%s). They are lost.", m.Made)
	return nil
}

func asideNote(aside string) string {
	if aside == "" {
		return ""
	}
	return " (what was there is kept as " + aside + ")"
}

func dirExists(p string) bool {
	fi, err := os.Stat(p)
	return err == nil && fi.IsDir()
}

// ownKey makes the key at path this user's own file, readable by that user only: what the
// server asks of it. It refuses a symbolic link.
func ownKey(path string) error {
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("the root key %s is not a regular file", path)
	}
	if err := os.Lchown(path, os.Geteuid(), os.Getegid()); err != nil {
		return fmt.Errorf("the root key %s could not be given to user %d: %v (give --secret-key-to a path this user can write, or run as the server's user)", path, os.Geteuid(), err)
	}
	return os.Chmod(path, 0o600)
}

func tokenNames(lines []authz.Line) string {
	var out []string
	for _, l := range lines {
		switch l.Type {
		case "agent":
			out = append(out, fmt.Sprintf("agent %s of %s", l.Name, l.Person))
		default:
			out = append(out, l.Type+" "+l.Name)
		}
	}
	if len(out) == 0 {
		return "no one"
	}
	slices.Sort(out)
	return strings.Join(slices.Compact(out), ", ")
}

type restoredNode struct{ name, incarnation string }

func nodeNames(ns []restoredNode) string {
	var out []string
	for _, n := range ns {
		out = append(out, n.name)
	}
	if len(out) == 0 {
		return "none"
	}
	return strings.Join(out, ", ")
}

func nodeNames2(names []string) string {
	if len(names) == 1 {
		return "node " + names[0]
	}
	return "nodes " + strings.Join(names, ", ")
}

type restoredFacts struct {
	logLast uint64
	index   string
	opened  int
	bad     []secrets.Unopened
	nodes   []restoredNode
	volumes []string
}

// readRestored reads, from the store on the throwaway copy, its index, its nodes' recorded
// sessions and its volumes, and opens every secret version it names.
func readRestored(ctx context.Context, s store.Store, prov *secrets.File, logLast uint64) (restoredFacts, error) {
	f := restoredFacts{logLast: logLast}
	v, err := s.Read(ctx, store.ScanBudget)
	if err != nil {
		return f, err
	}
	err = func() error {
		defer v.Close()
		return f.read(v)
	}()
	if err != nil {
		return f, err
	}
	if prov == nil {
		// No sealed file in the backup: every version the store names is missing.
		prov = secrets.Empty()
	}
	svc := &secrets.Service{Store: s, Provider: prov, Budget: store.ScanBudget}
	f.opened, f.bad, err = svc.OpenAll(ctx)
	return f, err
}

func (f *restoredFacts) read(v store.View) error {
	// The backup's last revision: its log's last index. The copy's own start may already
	// have added an entry of its own after it, which is not the backup's.
	idx := v.Index()
	idx.I = min(idx.I, f.logLast)
	f.index = idx.String()
	k, err := view.LoadKinds(v)
	if err != nil {
		return fmt.Errorf("%v (a store from a build whose kinds this build does not read: start the server of this build on a copy first)", err)
	}
	recs, err := view.NodeSessions(v, k)
	if err != nil {
		return err
	}
	for _, ns := range recs {
		if !ns.Removed {
			f.nodes = append(f.nodes, restoredNode{ns.Object.Name, ns.Incarnation.String()})
		}
	}
	ts, err := view.Tenants(v, k)
	if err != nil {
		return err
	}
	for _, t := range ts {
		kr, err := v.Kind(t.ID, "volume")
		if err != nil {
			continue
		}
		after := ""
		for {
			objs, err := v.List(t.ID, kr.Kind, after, 0)
			if err != nil {
				return err
			}
			for _, o := range objs {
				if o.State != store.Live {
					continue
				}
				node, _ := view.VolumeNode(v, k, o.ID)
				if node == "" {
					node = "no node fixed yet"
				} else {
					node = "on node " + node
				}
				f.volumes = append(f.volumes, fmt.Sprintf("volume %s in %s, %s", o.Name, t.Path, node))
			}
			if len(objs) < 1000 {
				break
			}
			after = objs[len(objs)-1].Name
		}
	}
	return nil
}
