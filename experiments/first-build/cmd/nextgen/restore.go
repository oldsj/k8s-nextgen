package main

import (
	"context"
	"crypto/hmac"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"go.etcd.io/raft/v3"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
	"github.com/oldsj/k8s-nextgen/internal/timing"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

const restoreUsage = "restore --from BACKUP --secret-key FILE --dir D [--tokens F] [--secret-key-to F] [--replace] [--node-lost NAME]... [--node-kept NAME]... [--accept-unauthenticated]\n       nextgen restore live [--server URL | --dir D]"

// serverUnit is where install.sh puts the server's unit; its ExecStart names the token file.
const serverUnit = "/etc/systemd/system/nextgen-server.service"

const backupUsage = "backup mac --dir BACKUP --secret-key FILE\n       nextgen " + backupPushUsage + "\n       nextgen " + backupFetchUsage

// runBackup is `nextgen backup mac`: it appends to a backup's MANIFEST the root key's id and
// a MAC of the MANIFEST under a key derived from the root key. scripts/home-trial/backup.sh
// runs it as its last step, where the key is readable; restore verifies it before it reads
// anything else of the backup.
//
// `nextgen backup push` and `fetch` (backup_store.go) send a sealed backup to the store's own
// repository at the target and bring one back (plans/lose-the-machine.md, slice L4).
func runBackup(args []string) int {
	if len(args) > 0 {
		switch args[0] {
		case "push":
			return runBackupPush(args[1:])
		case "fetch":
			return runBackupFetch(args[1:])
		}
	}
	fs := flag.NewFlagSet("backup mac", flag.ContinueOnError)
	dir := fs.String("dir", "", "one backup's directory, with its MANIFEST written")
	key := fs.String("secret-key", "", "the secrets root key")
	if len(args) < 1 || args[0] != "mac" {
		fmt.Fprintln(os.Stderr, "usage: nextgen", backupUsage)
		return exitError
	}
	if pos, err := cli.Parse(fs, args[1:]); err != nil || len(pos) != 0 || *dir == "" || *key == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen", backupUsage)
		return exitError
	}
	err := func() error {
		k, id, err := readRootKey(*key)
		if err != nil {
			return err
		}
		defer clear(k)
		root, err := os.OpenRoot(*dir)
		if err != nil {
			return err
		}
		defer root.Close()
		b, err := root.ReadFile("MANIFEST")
		if err != nil {
			return err
		}
		out, err := restore.Seal(b, id, func(body []byte) ([]byte, error) { return secrets.BackupMAC(k, body) })
		if err != nil {
			return err
		}
		// Written beside and renamed, so a MANIFEST is never half written.
		if err := root.WriteFile("MANIFEST.mac-tmp", out, 0o600); err != nil {
			return err
		}
		return root.Rename("MANIFEST.mac-tmp", "MANIFEST")
	}()
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen backup mac:", err)
		return exitError
	}
	return exitOK
}

// readRootKey reads the root key's file once. The file must be a regular file, not a link.
// The key stays in memory: the caller clears it.
func readRootKey(path string) (key []byte, id string, err error) {
	fi, err := os.Lstat(path)
	if err != nil || !fi.Mode().IsRegular() {
		return nil, "", fmt.Errorf("--secret-key %s is not a regular file: give the root key's own file", path)
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, "", err
	}
	defer clear(b)
	key, id, err = secrets.RootKey(b)
	if err != nil {
		return nil, "", fmt.Errorf("--secret-key %s is %v", path, err)
	}
	return key, id, nil
}

// runRestore puts a control plane back from one backup made by scripts/home-trial/backup.sh
// (plans/home-trial.md, "Build log: restore as a command" and "fixes from the third
// independent check (restore)"). The server must not be running.
//
// First it reads the root key, once, into memory, and checks the backup's MANIFEST against
// the MAC made under that key: a backup that anyone without the key wrote or changed is
// refused there. It then takes the lock a server of this store also takes, and holds it to
// its last line.
//
// Before anything is put in place it copies the backup's store beside the store's directory,
// each file read once through a root on the backup and checked against the MANIFEST, checks
// the log, opens the sealed secrets from the backup's own bytes, starts the store on a second
// copy and opens every secret version the store names, and reads the token file. Any failure
// or signal ends it there with nothing put in place and the scratch directory removed. The
// root key is written nowhere but where --secret-key-to says the server reads it.
//
// Then, in this order: the root key, the token file, and last the store's directory, by one
// rename. What was there before is kept beside each, named *.replaced-<time>, never removed.
// The store's directory carries a marker with the time and the backup's last revision.
//
// The token file is the one the server of this store reads: --tokens; else the file the
// server that last ran on the directory recorded there; else the one the installed unit
// starts it with; else the server's own default, DIR/tokens. When two of these disagree
// --tokens is required.
//
// The restored store is held: its server writes nothing outside the machine until a person
// says it is the live one, with `nextgen restore live`, which goes to the running server.
func runRestore(args []string) int {
	if len(args) > 0 && args[0] == "live" {
		return cli.RestoreLive(args[1:])
	}
	fs := flag.NewFlagSet("restore", flag.ContinueOnError)
	var o restoreOpts
	fs.StringVar(&o.from, "from", "", "one backup: a nextgen-<time> directory made by backup.sh")
	fs.StringVar(&o.key, "secret-key", "", "the secrets root key, as the owner holds it")
	fs.StringVar(&o.keyTo, "secret-key-to", "", "where the server reads its key: the key is put there (default: --secret-key stays where it is)")
	fs.StringVar(&o.dir, "dir", "", "the store's directory, as the server's --dir")
	fs.StringVar(&o.tokens, "tokens", "", "the token file, as the server's --tokens (default: the file the server of DIR reads, as it recorded or its unit says; else DIR/tokens)")
	fs.BoolVar(&o.replace, "replace", false, "replace a store, token file or key already there; each is kept beside it as *.replaced-<time>")
	fs.BoolVar(&o.unauth, "accept-unauthenticated", false, "restore a backup whose MANIFEST carries no MAC: anyone who could write its directory could have changed it")
	fs.Func("node-lost", "a node whose machine is gone or taken: its token and record end at the restore (repeatable)", func(s string) error {
		o.lost = append(o.lost, s)
		return nil
	})
	fs.Func("node-kept", "a node whose agent still runs or may come back: a new agent under its name waits for it (repeatable)", func(s string) error {
		o.kept = append(o.kept, s)
		return nil
	})
	if pos, err := cli.Parse(fs, args); err != nil || len(pos) != 0 || o.from == "" || o.key == "" || o.dir == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen", restoreUsage)
		return exitError
	}
	if err := doRestore(o); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen restore:", err)
		return exitError
	}
	return exitOK
}

type restoreOpts struct {
	from, key, keyTo, dir, tokens string
	replace, unauth               bool
	lost, kept                    []string
}

// nothing ends a refusal made before anything was put in place.
const nothing = " (nothing was changed)"

func doRestore(o restoreOpts) error {
	say := func(format string, a ...any) { fmt.Printf(format+"\n", a...) }
	fail := func(format string, a ...any) error { return fmt.Errorf(format+nothing, a...) }
	abs := func(p string) string {
		if a, err := filepath.Abs(p); err == nil {
			return a
		}
		return p
	}
	from, key, dir, tokens, lost, kept := abs(o.from), abs(o.key), abs(o.dir), o.tokens, o.lost, o.kept
	tokensHow := "given with --tokens"
	if tokens == "" {
		rec, unit := restore.RecordedTokens(dir), restore.UnitTokens(serverUnit, dir)
		switch {
		case rec != "" && unit != "" && rec != unit:
			return fail("--tokens is required: the server that last ran on %s read the token file %s, and the unit %s starts it with %s. Say which the server will read", dir, rec, serverUnit, unit)
		case rec != "":
			tokens, tokensHow = rec, "the file the server that last ran on "+dir+" read, as it recorded in "+filepath.Join(dir, restore.TokenFileRecord)
		case unit != "":
			tokens, tokensHow = unit, "the file the unit "+serverUnit+" starts the server with"
		default:
			tokens, tokensHow = filepath.Join(dir, "tokens"), "the server's default: no server has run on "+dir+" and no installed unit names it"
		}
	}
	tokens = abs(tokens)
	keyDst := key
	if o.keyTo != "" {
		keyDst = abs(o.keyTo)
	}
	inside := func(p, d string) bool { return p == d || strings.HasPrefix(p, d+string(filepath.Separator)) }
	real := func(p string) string {
		if r, err := filepath.EvalSymlinks(p); err == nil {
			return r
		}
		return p
	}
	if inside(real(key), real(from)) {
		return fail("the key %s is inside the backup %s: a backup must not hold its key", key, from)
	}
	if inside(real(dir), real(from)) || inside(real(from), real(dir)) {
		return fail("the backup %s and the store's directory %s are one inside the other", from, dir)
	}
	if inside(keyDst, dir) {
		return fail("the key would be kept at %s, inside the store's directory %s, where the next backup would copy it: keep it apart", keyDst, dir)
	}

	// A signal before anything is put in place ends the restore with its scratch directory
	// removed; once placing has begun it waits for the end. The handler is set before the
	// first file is made.
	var mu sync.Mutex
	placing, scratch := false, ""
	sigc := make(chan os.Signal, 2)
	signal.Notify(sigc, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(sigc)
	go func() {
		for sig := range sigc {
			mu.Lock()
			if placing {
				mu.Unlock()
				fmt.Fprintf(os.Stderr, "nextgen restore: %v came while things were being put in place: the restore finishes first\n", sig)
				continue
			}
			// The store on the copy may still be writing there: remove until it is gone.
			for i := 0; scratch != "" && i < 50; i++ {
				os.RemoveAll(scratch)
				if _, err := os.Lstat(scratch); err != nil {
					break
				}
				time.Sleep(10 * time.Millisecond)
			}
			fmt.Fprintf(os.Stderr, "nextgen restore: ended by %v before anything was put in place; its scratch directory is removed%s\n", sig, nothing)
			os.Exit(exitError)
		}
	}()

	// The key, once, into memory. kraw is the file's own bytes, for --secret-key-to.
	kraw, err := os.ReadFile(key)
	if err != nil {
		return fail("--secret-key: %v", err)
	}
	defer clear(kraw)
	rk, keyID, err := readRootKey(key)
	if err != nil {
		return fail("%v", err)
	}
	defer clear(rk)

	// The backup is authenticated before anything else of it is read or believed.
	b, err := restore.OpenBackup(from)
	if err != nil {
		return fail("%v", err)
	}
	defer b.Root.Close()
	m := b.M
	switch {
	case m.MAC == nil && !o.unauth:
		return fail("the backup %s carries no MAC in its MANIFEST: it was made before backups were authenticated, or its MANIFEST was written again by someone without the root key. Nothing shows who wrote it or whether it was changed.\n"+
			"  To restore it all the same, give --accept-unauthenticated. That trusts everyone who could write the backup's directory since it was made as you trust the control plane's own disk: one added line in its token file is an administrator of the restored installation, and any object in its store may have been changed", from)
	case m.MAC == nil:
		say("WARNING: this backup carries no MAC and is restored because --accept-unauthenticated was given. Its files match its MANIFEST, and nothing shows who wrote the MANIFEST. Whoever could write %s could have added an administrator's token or changed any object. Read the token list at the end, line by line.", from)
	case m.KeyID != keyID:
		return fail("the backup %s was made under root key %s, and the key given is key %s: a wrong key", from, m.KeyID, keyID)
	default:
		want, err := secrets.BackupMAC(rk, m.Body)
		if err != nil {
			return fail("%v", err)
		}
		if !hmac.Equal(want, m.MAC) {
			return fail("the backup %s does not verify under the root key: its MANIFEST was changed after the backup was made, by someone without the key. Do not use it", from)
		}
	}
	if len(m.Under("server/snap/")) == 0 || m.Files["tokens"] == "" {
		return fail("the backup %s names no snapshot or no token file in its MANIFEST: not a whole backup", from)
	}

	// The lock a server of this store takes too, held to the last line; then the store's own.
	lock, err := restore.Lock(dir, true)
	if err != nil {
		return fail("%v", err)
	}
	defer lock.Close()
	if restore.InUse(dir) {
		return fail("a server is running on %s: stop it first (on a machine set up by install.sh: systemctl stop nextgen-agent nextgen-gateway nextgen-server)", dir)
	}
	swept, err := restore.Sweep(dir)
	if err != nil {
		return fail("%v", err)
	}
	for _, d := range swept {
		say("removed %s, the scratch directory an earlier restore left when it was killed", d)
	}

	stamp := time.Now().UTC().Format("20060102T150405Z")
	var would []string
	holds := restore.Holds(dir)
	if len(holds) > 0 {
		would = append(would, fmt.Sprintf("the store's directory %s, which holds %s; kept as %s.replaced-%s", dir, strings.Join(holds, "; "), dir, stamp))
	}
	// The token file on this machine now, if any: what the backup's is compared with.
	var cur []authz.Line
	curRead := false
	if t, err := authz.LoadTokens(tokens); err == nil {
		cur, curRead = t.Lines(), true
	}
	tokOld := false
	if _, err := os.Lstat(tokens); err == nil && !inside(tokens, dir) {
		tokOld = true
		line := fmt.Sprintf("the token file %s", tokens)
		if curRead {
			line += fmt.Sprintf(", which holds %s: every token in it that the backup does not hold stops working", tokenNames(cur))
		}
		would = append(would, line+fmt.Sprintf("; kept as %s.replaced-%s", tokens, stamp))
	}
	keyOld := false
	if _, err := os.Lstat(keyDst); err == nil && keyDst != key && !restore.SameFile(keyDst, key) {
		keyOld = true
		would = append(would, fmt.Sprintf("the root key %s, a different key: whatever it sealed can be read only with it; kept as %s.replaced-%s", keyDst, keyDst, stamp))
	}
	if len(would) > 0 && !o.replace {
		return fail("this restore would replace:\n  %s\ngive --replace to go on; each is kept beside the new one, never removed", strings.Join(would, "\n  "))
	}

	// The copies, beside the store's directory so the last step is one rename. The scratch
	// directory holds the backup's store twice and its token file, and never the key.
	parent := filepath.Dir(dir)
	mu.Lock()
	scratch = fmt.Sprintf("%s%d", restore.ScratchPrefix(dir), os.Getpid())
	err = os.Mkdir(scratch, 0o700)
	mu.Unlock()
	if err != nil {
		return fail("%v", err)
	}
	defer func() {
		if err := os.RemoveAll(scratch); err != nil {
			fmt.Fprintf(os.Stderr, "nextgen restore: %s is left behind: the next restore removes it (%v)\n", scratch, err)
		}
	}()
	sroot, err := os.OpenRoot(scratch)
	if err != nil {
		return fail("%v", err)
	}
	defer sroot.Close()
	newDir, check, newTok := filepath.Join(scratch, "server"), filepath.Join(scratch, "check"), filepath.Join(scratch, "tokens")
	n, err := b.CopyTree("server/", sroot, "server")
	if err != nil {
		return fail("%v", err)
	}
	if _, err := b.CopyTree("server/", sroot, "check"); err != nil {
		return fail("%v", err)
	}
	tokBytes, err := b.ReadVerified("tokens")
	if err != nil {
		return fail("%v", err)
	}
	if err := sroot.WriteFile("tokens", tokBytes, 0o600); err != nil {
		return fail("%v", err)
	}
	auth := "its MANIFEST verified under the root key"
	if m.MAC == nil {
		auth = "its MANIFEST NOT authenticated"
	}
	say("1. the backup %s, made %s, %s: %d files of the store and the token file copied and checked against it", filepath.Base(from), m.Made, auth, n)

	toks, err := authz.LoadTokens(newTok)
	if err != nil {
		return fail("the backup's token file does not read: %v", err)
	}
	backupLines := toks.Lines()
	if _, err := raftlog.Verify(check); err != nil {
		return fail("the backup's log does not verify: %v", err)
	}
	// The sealed file is opened from the backup's own bytes, read once and checked, with the
	// key in memory.
	var prov *secrets.File
	if _, ok := m.Files["server/"+secrets.FileName]; ok {
		sealed, err := b.ReadVerified("server/" + secrets.FileName)
		if err != nil {
			return fail("%v", err)
		}
		if prov, err = secrets.OpenSealed(sealed, rk); err != nil {
			return fail("%v", err)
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
	// This release's plan for the store, as a dry run (plans/stage3.md, slice 1): a store a
	// newer release brought forward is refused, as the server refuses it, and so is one whose
	// changes this release does not bring forward. An older store is brought forward at the next
	// start (ADR 0020's restore option A), and the restored store is then not exactly the state
	// that was backed up.
	if err := admission.WaitApplied(ctx, s, time.Minute); err != nil {
		s.Close()
		return fail("the backup's store does not read: %v", err)
	}
	plan, err := admission.ReadPlan(ctx, s, store.ScanBudget)
	if err != nil {
		s.Close()
		return fail("the backup's store does not read: %v", err)
	}
	if plan.Refusal != nil {
		s.Close()
		for _, l := range plan.Lines() {
			say("  %s", l)
		}
		return fail("the backup's store is not one this release opens: %v", plan.Refusal)
	}
	if plan.Changes() {
		say("   the store is at cluster version %d; release %d brings it forward at the next start, in one finalize entry:", plan.From, plan.To)
		for _, l := range plan.Lines() {
			say("  %s", l)
		}
	}
	facts, err := readRestored(ctx, s, prov, m.LogLast)
	s.Close()
	if err != nil {
		return fail("the backup's store does not read: %v", err)
	}
	if len(facts.bad) > 0 {
		var lines []string
		for _, x := range facts.bad {
			why := "does not open with this key"
			if x.Missing {
				why = "is missing from the backup's sealed file"
			}
			lines = append(lines, fmt.Sprintf("secret %s version %d in %s %s", x.Name, x.Version, x.Tenant, why))
		}
		return fail("%d secret versions the store names cannot be read:\n  %s\n%d others open. Use a backup whose sealed file and store were taken together, and the key they were sealed under", len(lines), strings.Join(lines, "\n  "), facts.opened)
	}
	if prov == nil && facts.opened == 0 {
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
			"  --node-lost NAME  its machine is gone, or taken, or its agent's directory is. Its token is left out of the restored token file and its record and key end at the server's first start: the old agent, if it still runs, is refused, and a node enrols under the name only with a token added after the restore, as a new node with a new key\n"+
			"  --node-kept NAME  its agent still runs or may come back: it reconnects as itself with its token, and a new agent under the name waits %.0f s for it",
			nodeNames2(unsaid), grace.Seconds())
	}
	slices.Sort(lost)
	lost = slices.Compact(lost)
	// A lost node's token lines are left out: its old agent is refused from the first request.
	lostLines := map[string]int{}
	for _, name := range lost {
		k, err := authz.RemoveTokens(newTok, authz.Principal{Node: name})
		if err != nil {
			return fail("the token file could not be written without node %s's lines: %v", name, err)
		}
		lostLines[name] = k
	}
	placeTok, err := os.ReadFile(newTok)
	if err != nil {
		return fail("%v", err)
	}
	if toks, err = authz.LoadTokens(newTok); err != nil {
		return fail("%v", err)
	}

	// Into place: the key, the token file, then the store by one rename. From here a signal
	// waits: a restore stopped between the renames would leave a store without its tokens.
	// The marker's time is kept as fine as the clock gives it: the server compares each lost
	// node's token lines with it exactly (authz.RefuseNodes).
	mk := restore.Marker{At: time.Now().UTC(), Backup: filepath.Base(from), Made: m.Made,
		SnapshotIndex: m.SnapshotIndex, LogLast: m.LogLast, Index: facts.index, NodesLost: lost, Authenticated: m.MAC != nil,
		Tokens: tokens, Held: true}
	if mk.NodesLost == nil {
		mk.NodesLost = []string{}
	}
	if err := restore.WriteMarker(newDir, mk); err != nil {
		return fail("%v", err)
	}
	if err := restore.SyncDir(newDir); err != nil {
		return fail("%v", err)
	}
	mu.Lock()
	placing = true
	mu.Unlock()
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
			if err := restore.PlaceBytes(kraw, keyDst, keyDst+".replaced-"+stamp); err != nil {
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
		if err := restore.PlaceBytes(placeTok, tokens, tokens+".replaced-"+stamp); err != nil {
			return half(err)
		}
		done = append(done, "the token file at "+tokens+asideNote(aside))
	} else {
		// The server's default: the token file inside the store's directory.
		rel, _ := filepath.Rel(dir, tokens)
		if err := restore.PlaceBytes(placeTok, filepath.Join(newDir, rel), ""); err != nil {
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
	// RESTORED is said only of the store that is in place now, under the lock still held.
	if got, err := restore.ReadMarker(dir); err != nil || got == nil || !got.At.Equal(mk.At) || got.Backup != mk.Backup || restore.InUse(dir) {
		return fmt.Errorf("the store now at %s is not the one this restore put there, or a server took it while the restore ran: stop every server of it and run the restore again with --replace", dir)
	}
	say("3. in place: the store at %s%s; the token file at %s; the root key at %s. Each is owned by user %d, readable by that user only",
		dir, asideNote(aside), tokens, keyDst, os.Geteuid())
	for _, d := range done {
		if strings.Contains(d, "kept as") {
			say("   %s", d)
		}
	}
	say("   the token file is %s", tokensHow)
	say("   marked restored at %s from backup %s, whose last revision is index %s", mk.At.Format(time.RFC3339), mk.Backup, mk.Index)
	say("")
	say("RESTORED. Start the server as the user that ran this command:")
	say("  nextgen server --dir %s --tokens %s --secret-key %s [the flags it ran with]", dir, tokens, keyDst)
	say("  It must read that token file. A server started with another says so at its start, and the tokens in force are then that file's, not the backup's.")
	say("")
	say("HELD. The restored control plane writes nothing outside this machine: no DNS record is written or removed, no certificate is ordered and no challenge is answered; backup.sh makes no backup.")
	say("  A copy of a control plane has the cluster's identifier and root key, so nothing outside can tell it from the original: two of them on one zone remove each other's records.")
	say("  Only you know whether this is the live one. If it is, and the control plane it replaces will not write again, say so once the server runs, with a person's admin token:")
	say("    nextgen restore live")
	say("  A drill never says it. Until it is said, `nextgen status` shows held, and every domain, certificate, route and DNS record shown by `nextgen get` says why.")
	say("")
	// An expired line is restored as it was and is still refused, so it is not said to work.
	now := time.Now()
	var live, expired []authz.Line
	for _, l := range toks.Lines() {
		if l.Expired(now) {
			expired = append(expired, l)
		} else {
			live = append(live, l)
		}
	}
	say("TOKENS ARE AS OF THE BACKUP (made %s). The restored token file holds exactly %d lines, and each of these %d works again from the server's start, whatever was removed since:", m.Made, len(toks.Lines()), len(live))
	for _, l := range live {
		say("    %s", tokenLine(l))
	}
	if len(expired) > 0 {
		say("  These %d have expired and stay refused (A0100): make a new token for each that is still wanted.", len(expired))
		for _, l := range expired {
			say("    %s; expired %s", tokenLine(l), l.Expires)
		}
	}
	for _, name := range lost {
		say("  Left out: the %d token line(s) of node %s, given as lost. The marker in the store names it: the server refuses every token of that node added before this restore (%s), whatever token file it reads.", lostLines[name], name, mk.At.Format(time.RFC3339Nano))
	}
	had := func(set []authz.Line, l authz.Line) bool {
		return slices.ContainsFunc(set, func(x authz.Line) bool { return x.Hash == l.Hash })
	}
	if curRead {
		var back, gone []string
		for _, l := range live {
			if !had(cur, l) {
				back = append(back, tokenLine(l))
			}
		}
		for _, l := range cur {
			if !had(backupLines, l) {
				gone = append(gone, tokenLine(l))
			}
		}
		if len(back) > 0 {
			say("  In the backup and NOT in the token file this restore replaced (%s). If one of these was removed on purpose since the backup, it works again: remove it again with `nextgen token remove --file %s ...`:", tokens, tokens)
			for _, l := range back {
				say("    %s", l)
			}
		}
		if len(gone) > 0 {
			say("  In the replaced token file and not in the backup: these stop working (A0100).")
			for _, l := range gone {
				say("    %s", l)
			}
		}
		if len(back) == 0 && len(gone) == 0 {
			say("  The token file this restore replaced held the same tokens.")
		}
	} else {
		say("  No token file was on this machine to compare with. If a token was removed after the backup was made, it works again: check the list above and `nextgen token remove --file %s ...` what should not be there.", tokens)
	}
	say("  The file holds hashes only. A token you still hold works as before. A token that lived only on the lost machine is gone: make a new one, which the running server sees within a second.")
	seen := map[string]bool{}
	for _, l := range toks.Lines() {
		var c string
		switch l.Type {
		case "person":
			c = fmt.Sprintf("nextgen token add --file %s --person %s --role %s", tokens, l.Name, strings.Join(l.Roles, " --role "))
		case "agent":
			c = fmt.Sprintf("nextgen token add --file %s --person %s --agent %s --role %s", tokens, l.Person, l.Name, strings.Join(l.Roles, " --role "))
		case "node":
			c = fmt.Sprintf("nextgen token add --file %s --node %s   # then give it to that node's agent (install.sh keeps it in /etc/nextgen/agent.env)", tokens, l.Name)
		}
		if l.Tenant != "" && l.Tenant != "root" && l.Type != "node" {
			c += " --tenant " + l.Tenant + "   # below the root: bound to that tenant and those below it" // the token stays bound to its tenant
		}
		if !seen[c] {
			seen[c] = true
			say("    %s", c)
		}
	}
	for _, name := range lost {
		say("    nextgen token add --file %s --node %s   # for the machine that takes the lost node's name", tokens, name)
	}
	say("")
	say("What this backup does not hold, and what to do for each:")
	say("- The server's flags. They are not in the store or the backup: start the server with the flags it ran with, such as --listen and --dns-authority. install.sh keeps them in /etc/nextgen/server.env (NEXTGEN_SERVER_FLAGS), which is not backed up.")
	say("- The backup's own settings: where backups go and how many are kept (install.sh keeps them in /etc/nextgen/backup.env). Set them again, or no backup is taken from now on.")
	say("- The nodes' sessions.")
	for _, nd := range facts.nodes {
		if slices.Contains(lost, nd.name) {
			say("    node %s: lost, as you said. Its token is not in the restored file, and its record (incarnation %s) and key end at the server's first start. The server refuses any token of it added before this restore, in whatever token file it reads, so its old agent stays out if it still runs. A node enrols under the name only with a token added after the restore, as a new node with a new key.", nd.name, nd.incarnation)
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

// tokenLine is one token line as restore lists it: never de-duplicated, since two lines for
// one name are two tokens.
func tokenLine(l authz.Line) string {
	who := l.Type + " " + l.Name
	if l.Type == "agent" {
		who = fmt.Sprintf("agent %s of %s", l.Name, l.Person)
	}
	added := "added " + l.Added
	if l.Added == "" {
		added = "added before lines carried a time"
	}
	return fmt.Sprintf("%-24s roles %-8s %s; sha256 %s…", who, strings.Join(l.Roles, ","), added, hex.EncodeToString(l.Hash[:6]))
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
		var after store.Position
		for {
			objs, nextPos, err := v.List(t.ID, kr.Kind, after, 0)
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
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	return nil
}
