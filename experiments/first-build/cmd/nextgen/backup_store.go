package main

import (
	"context"
	"crypto/hmac"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/restic"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// The store's own backup leaves the machine (plans/lose-the-machine.md, slice L4).
//
//   - `nextgen backup push` sends one sealed backup that backup.sh made to the store's own
//     repository at the target, under the store's own key (secrets.BackupStoreKey), and writes
//     backup.last in the store's directory. scripts/home-trial/backup.sh runs it as its last
//     stage.
//   - `nextgen backup fetch` brings the newest of them back on any machine, into a directory that
//     is not there yet, given the target, a credential that may read and the root key's file. A
//     wrong key brings nothing.
//
// The repository holds the backup directory's contents at its top: server/, tokens, agent/ and
// the MANIFEST. A fetched directory is what backup.sh would have left in its directory target, so
// `nextgen restore --from` and install.sh's secrets.adopt take it as they are.
//
// One store writes the repository ("Build log: losefix"). Each backup is tagged store=ID, the
// store's identity (the root tenant's), as a volume's backup is. Before it sends to a repository
// that already holds backups, push reads the newest one's tag, and sends nothing when another
// store wrote it and this store does not carry on from it: the backup target's continues, which
// `nextgen backup continue --store ID` sets, read from the store's own server. A backup with no
// store tag, or store=none (one made before this, or by hand), stops nobody.
const (
	backupPushUsage  = "backup push --from BACKUP --dir STORE --target URL --credential FILE --secret-key FILE [--cacert FILE] [--restic PATH] [--cache D] [--timeout D]"
	backupFetchUsage = "backup fetch --target URL --credential FILE --secret-key FILE --to DIR [--id ID] [--cacert FILE] [--restic PATH] [--timeout D]"
)

// storeTag marks the store's own backups in its repository.
const storeTag = "nextgen-store"

// tagValue is the value of a backup's tag k=V, or "".
func tagValue(tags []string, k string) string {
	for _, t := range tags {
		if v, ok := strings.CutPrefix(t, k+"="); ok {
			return v
		}
	}
	return ""
}

// otherStore says whether the newest of the store's backups in ss (tagged nextgen-store) was
// written by a store that is not self, not continues, and not none or nothing, and returns that
// backup and its store. The rule is the node's for a volume's repository
// (internal/agent/agent/backup.go, otherWriter).
func otherStore(ss []restic.Snapshot, self, continues string) (restic.Snapshot, string, bool) {
	var mine []restic.Snapshot
	for _, x := range ss {
		if slices.Contains(x.Tags, storeTag) {
			mine = append(mine, x)
		}
	}
	n, ok := restic.Newest(mine)
	if !ok {
		return n, "", false
	}
	switch s := tagValue(n.Tags, "store"); {
	case s == "" || s == "none" || s == self:
		return n, s, false
	case continues != "" && s == continues:
		return n, s, false
	default:
		return n, s, true
	}
}

// writtenBy says which store wrote backup s, as `view volume` says it for a volume.
func writtenBy(s restic.Snapshot) string {
	switch by := tagValue(s.Tags, "store"); by {
	case "", "none":
		return "which names no store that wrote it"
	default:
		return "written by store " + by
	}
}

// openSealed opens the backup at dir and checks it whole under the root key: the MANIFEST's key
// is this key, its MAC verifies, and every file matches it with nothing else beside. It returns
// the manifest and how many files it checked.
func openSealed(dir string, k []byte, id string) (restore.Manifest, int, error) {
	b, err := restore.OpenBackup(dir)
	if err != nil {
		return restore.Manifest{}, 0, err
	}
	defer b.Root.Close()
	m := b.M
	switch {
	case m.MAC == nil:
		return m, 0, fmt.Errorf("the backup carries no MAC in its MANIFEST: it is not one backup.sh sealed")
	case m.KeyID != id:
		return m, 0, fmt.Errorf("the backup was sealed under root key %s, and the key given is key %s: not the key that made it", m.KeyID, id)
	}
	want, err := secrets.BackupMAC(k, m.Body)
	if err != nil {
		return m, 0, err
	}
	if !hmac.Equal(want, m.MAC) {
		return m, 0, fmt.Errorf("the backup's MANIFEST does not verify under root key %s: it was changed after it was sealed", id)
	}
	n, err := b.VerifyAll()
	if err != nil {
		return m, 0, err
	}
	return m, n, nil
}

// storeClient is the client for the store's own repository: the credential's file, the root
// key's file, restic. It returns the client, the root key's identifier and the store key's.
func storeClient(target, credFile, keyFile, cacert, bin, cache string) (*restic.Client, []byte, string, string, error) {
	user, pass, err := readCredential(credFile)
	if err != nil {
		return nil, nil, "", "", err
	}
	k, id, err := readRootKey(keyFile)
	if err != nil {
		return nil, nil, "", "", err
	}
	sk, err := secrets.BackupStoreKey(k)
	if err != nil {
		clear(k)
		return nil, nil, "", "", err
	}
	tool, err := restic.Find(bin)
	if err != nil {
		clear(k)
		clear(sk)
		return nil, nil, "", "", err
	}
	c := &restic.Client{Tool: tool, Repo: restic.Repo{Address: target, Username: user, Password: pass, Key: sk, CACert: cacert, CacheDir: cache}}
	return c, k, id, secrets.BackupKeyID(sk), nil
}

// runBackupPush is `nextgen backup push`. It refuses on a held control plane and writes no
// backup.last then: a restored store that nobody has said is the live one writes nothing
// outside the machine. Every other failure after the flags are read is written to backup.last
// as not ok, with one line, and the command exits 1.
func runBackupPush(args []string) int {
	fs := flag.NewFlagSet("backup push", flag.ContinueOnError)
	from := fs.String("from", "", "one sealed backup's directory, made by backup.sh")
	dir := fs.String("dir", "", "the store's directory: backup.last is written there")
	target := fs.String("target", "", "the store's repository at the target: https://host/path, or http:// to this machine")
	cred := fs.String("credential", "", "a file of one line, USER:PASSWORD, readable by its owner only")
	key := fs.String("secret-key", "", "the root key's file")
	cacert := fs.String("cacert", "", "the certificate authority of a target with a private one")
	bin := fs.String("restic", "", "the restic binary (default: restic on PATH)")
	cache := fs.String("cache", "", "restic's cache directory (default: restic's own)")
	timeout := fs.Duration("timeout", 30*time.Minute, "stop restic after this long: it waits without end on a silent target")
	usage := func() int { fmt.Fprintln(os.Stderr, "usage: nextgen", backupPushUsage); return exitError }
	if pos, err := cli.Parse(fs, args); err != nil || len(pos) != 0 || *from == "" || *dir == "" || *target == "" || *cred == "" || *key == "" {
		return usage()
	}
	if m, err := restore.ReadMarker(*dir); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen backup push:", err)
		return exitError
	} else if m != nil && m.Held {
		fmt.Fprintf(os.Stderr, "nextgen backup push: the store at %s was restored and is held: it sends nothing off the machine until a person says it is the live one (nextgen restore live)\n", *dir)
		return exitError
	}
	var index uint64
	record := func(l restore.BackupLast) error {
		l.Time, l.Index = time.Now().UTC(), index
		return restore.WriteBackupLast(*dir, l)
	}
	failed := func(err error) int {
		line := oneLine(err.Error())
		fmt.Fprintln(os.Stderr, "nextgen backup push: the backup did not leave the machine:", line)
		if werr := record(restore.BackupLast{OK: false, Error: line}); werr != nil {
			fmt.Fprintln(os.Stderr, "nextgen backup push: and backup.last could not be written:", werr)
		}
		return exitError
	}
	// This store's identity and the store it carries on from, from its own server: without
	// them it cannot tell whether another store wrote the newest backup at the target.
	self, continues, err := cli.StoreSelf(*dir)
	if err != nil {
		return failed(fmt.Errorf("this store's identity could not be read from its server, so nothing was sent: the store's repository may hold another store's backups (%v)", err))
	}
	c, k, id, skID, err := storeClient(*target, *cred, *key, *cacert, *bin, *cache)
	if err != nil {
		return failed(err)
	}
	defer clear(c.Repo.Key)
	m, n, err := openSealed(*from, k, id)
	clear(k)
	if err != nil {
		return failed(fmt.Errorf("the backup to send does not check out: %v", err))
	}
	index = m.LogLast
	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	made, err := c.Ensure(ctx)
	if err != nil {
		if e := (*restic.Error)(nil); errors.As(err, &e) && e.Kind == restic.KindWrongKey {
			return failed(fmt.Errorf("the store's repository at the target does not open under root key %s (store key %s): another key made it", id, skID))
		}
		return failed(err)
	}
	// One writer: a repository this run did not make may hold another store's newest backup.
	if !made {
		ss, err := c.Snapshots(ctx)
		if err != nil {
			return failed(fmt.Errorf("the store's repository at the target could not be listed before sending, so nothing was sent: %v", err))
		}
		if nb, by, other := otherStore(ss, self, continues); other {
			return failed(fmt.Errorf("the newest backup in the store's repository at the target, %s taken %s, was written by store %s, and this store, %s, does not carry on from it; nothing was sent. If this store replaces store %s: nextgen backup continue --store %s",
				shortID(nb.ID), nb.Time.UTC().Format(time.RFC3339), by, self, by, by))
		}
	}
	tags := []string{storeTag, "made-" + m.Made, fmt.Sprintf("log-%d", m.LogLast), "key-" + id, "store=" + self}
	s, err := c.Backup(ctx, *from, tags)
	if err != nil {
		return failed(err)
	}
	// Good: the target lists it by its identifier, asked again by a new run of restic.
	ss, err := c.Snapshots(ctx)
	if err != nil {
		return failed(fmt.Errorf("sent, then the list could not be read: %v", err))
	}
	if !slices.ContainsFunc(ss, func(x restic.Snapshot) bool { return x.ID == s.ID }) {
		return failed(fmt.Errorf("sent, and the target does not list backup %s", shortID(s.ID)))
	}
	if err := record(restore.BackupLast{OK: true, ID: s.ID}); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen backup push: the backup left the machine and backup.last could not be written:", err)
		return exitError
	}
	how := "to the store's repository"
	if made {
		how = "to the store's repository, made by this run"
	}
	fmt.Printf("pushed backup %s %s at the target: made %s, log index %d, %d files, %d bytes added of %d read; the target lists it, one of %d; tagged store %s; store key %s under root key %s; backup.last written\n",
		shortID(s.ID), how, m.Made, m.LogLast, n, s.BytesAdded, s.BytesProcessed, len(ss), self, skID, id)
	return exitOK
}

// runBackupFetch is `nextgen backup fetch`. It needs no server and no store: only the target,
// a credential that may read and the root key's file. It restores into a scratch directory
// beside --to, checks the MANIFEST's MAC under the key and every file against it, and only then
// renames the scratch to --to. A wrong key stops at the target's first answer, before anything is
// made.
func runBackupFetch(args []string) int {
	fs := flag.NewFlagSet("backup fetch", flag.ContinueOnError)
	target := fs.String("target", "", "the store's repository at the target: https://host/path, or http:// to this machine")
	cred := fs.String("credential", "", "a file of one line, USER:PASSWORD, readable by its owner only")
	key := fs.String("secret-key", "", "the root key's file")
	to := fs.String("to", "", "a directory that is not there yet: the backup is put there")
	id := fs.String("id", "", "a backup's identifier (default: the newest)")
	cacert := fs.String("cacert", "", "the certificate authority of a target with a private one")
	bin := fs.String("restic", "", "the restic binary (default: restic on PATH)")
	timeout := fs.Duration("timeout", 30*time.Minute, "stop restic after this long")
	usage := func() int { fmt.Fprintln(os.Stderr, "usage: nextgen", backupFetchUsage); return exitError }
	if pos, err := cli.Parse(fs, args); err != nil || len(pos) != 0 || *target == "" || *cred == "" || *key == "" || *to == "" {
		return usage()
	}
	fail := func(format string, a ...any) int {
		fmt.Fprintf(os.Stderr, "nextgen backup fetch: "+format+"; nothing was written\n", a...)
		return exitError
	}
	dst, err := filepath.Abs(*to)
	if err != nil {
		return fail("%v", err)
	}
	if _, err := os.Lstat(dst); err == nil {
		return fail("--to %s is there already: give a directory that is not there yet", dst)
	}
	if fi, err := os.Stat(filepath.Dir(dst)); err != nil || !fi.IsDir() {
		return fail("--to's parent %s is not a directory", filepath.Dir(dst))
	}
	// restic's cache is a directory of its own, removed at the end, so a fetch leaves nothing
	// behind but --to.
	cache, err := os.MkdirTemp("", "nextgen-fetch-cache-")
	if err != nil {
		return fail("%v", err)
	}
	defer os.RemoveAll(cache)
	c, k, rid, skID, err := storeClient(*target, *cred, *key, *cacert, *bin, cache)
	if err != nil {
		return fail("%v", err)
	}
	defer clear(k)
	defer clear(c.Repo.Key)
	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	ss, err := c.Snapshots(ctx)
	if err != nil {
		if e := (*restic.Error)(nil); errors.As(err, &e) {
			switch e.Kind {
			case restic.KindWrongKey:
				return fail("the store's repository at the target does not open under root key %s (store key %s): this is not the key that made its backups", rid, skID)
			case restic.KindNoRepo:
				return fail("the target holds no store's repository at this address")
			}
		}
		return fail("%v", err)
	}
	var pick *restic.Snapshot
	for i := range ss {
		x := &ss[i]
		if !slices.Contains(x.Tags, storeTag) {
			continue
		}
		if *id != "" {
			if strings.HasPrefix(x.ID, *id) {
				pick = x
			}
			continue
		}
		if pick == nil || !x.Time.Before(pick.Time) {
			pick = x
		}
	}
	if pick == nil {
		if *id != "" {
			return fail("the store's repository holds no backup %s", *id)
		}
		return fail("the store's repository holds no backup of the store")
	}
	scratch, err := os.MkdirTemp(filepath.Dir(dst), "."+filepath.Base(dst)+".fetch-")
	if err != nil {
		return fail("%v", err)
	}
	done := false
	defer func() {
		if !done {
			os.RemoveAll(scratch)
		}
	}()
	if err := c.Restore(ctx, pick.ID, scratch); err != nil {
		return fail("%v", err)
	}
	m, n, err := openSealed(scratch, k, rid)
	if err != nil {
		return fail("backup %s came back and does not check out: %v", shortID(pick.ID), err)
	}
	if err := os.Chmod(scratch, 0o700); err != nil {
		return fail("%v", err)
	}
	if err := os.Rename(scratch, dst); err != nil {
		return fail("%v", err)
	}
	done = true
	restore.SyncDir(filepath.Dir(dst))
	fmt.Printf("fetched backup %s, taken %s, %s (made %s, log index %d), into %s: %d files, each matching the MANIFEST, and its MAC verifies under root key %s\n",
		shortID(pick.ID), pick.Time.UTC().Format(time.RFC3339), writtenBy(*pick), m.Made, m.LogLast, dst, n, rid)
	return exitOK
}

func shortID(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

func oneLine(s string) string {
	return strings.Join(strings.Fields(s), " ")
}
