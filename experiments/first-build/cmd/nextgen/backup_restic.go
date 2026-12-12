package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/restic"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// The commands of plans/lose-the-machine.md, slice L0b:
//
//   - `nextgen backup key check` prints the identifier of the root key in a file, and with --dir
//     says whether that key is the one the store at DIR is sealed under: the check of a hand copy.
//   - `nextgen backup try` runs one restic operation through internal/restic against one
//     volume's repository, with the key derived from the root key. It is the slice's test bed, run
//     by scripts/restic-wrapper.sh; the node's own backup (L3, `nextgen agent backup`) and what a
//     person runs with no cluster (L7: list, status, prune) replace it.
//
// The backup mode is dispatched in restore.go, which another slice holds; init adds these two
// in front of it rather than edit that file.
const (
	backupKeyUsage = "backup key check --secret-key FILE [--dir D] [--tenant PATH --volume NAME | --store]"
	backupTryUsage = "backup try init|push|list|restore|unlock|prune --repo URL --credential FILE --secret-key FILE (--tenant PATH --volume NAME | --store) [--restic PATH] [--cacert FILE] [--cache D] [--timeout D] [push: --dir D [--tag T]...] [restore: --id ID --to D] [prune: --keep N]"
)

func init() {
	prev := modes["backup"]
	modes["backup"] = mode{
		usage: prev.usage + "\n       nextgen " + backupKeyUsage + "\n       nextgen " + backupTryUsage,
		run: func(args []string) int {
			if len(args) > 0 {
				switch args[0] {
				case "key":
					return runBackupKey(args[1:])
				case "try":
					return runBackupTry(args[1:])
				}
			}
			return prev.run(args)
		},
	}
}

// runBackupKey is `nextgen backup key check`. Its first line is "key ID", the root key's
// identifier: the same for a file and an exact copy of it, another for another key. `nextgen
// status` does not print the running key's identifier yet (the server's files are another
// slice's); --dir reads the store's sealed file in its place, which names the key it is sealed
// under, and opens its check value with the key given, so a copy that only matches the
// identifier is not taken.
func runBackupKey(args []string) int {
	fs := flag.NewFlagSet("backup key check", flag.ContinueOnError)
	key := fs.String("secret-key", "", "the root key's file, or a copy of it")
	dir := fs.String("dir", "", "a store's directory: say whether the key is the one its sealed file is sealed under")
	tenant := fs.String("tenant", "", "a tenant's path: print the identifier of its volume's repository key")
	volume := fs.String("volume", "", "the volume's name, with --tenant")
	store := fs.Bool("store", false, "print the identifier of the store's own repository key")
	usage := func() int { fmt.Fprintln(os.Stderr, "usage: nextgen", backupKeyUsage); return exitError }
	if len(args) < 1 || args[0] != "check" {
		return usage()
	}
	if pos, err := cli.Parse(fs, args[1:]); err != nil || len(pos) != 0 || *key == "" || (*tenant == "") != (*volume == "") || (*store && *tenant != "") {
		return usage()
	}
	fail := func(err error) int { fmt.Fprintln(os.Stderr, "nextgen backup key check:", err); return exitError }
	k, id, err := readRootKey(*key)
	if err != nil {
		return fail(err)
	}
	defer clear(k)
	fmt.Printf("key %s\n", id)
	if *tenant != "" {
		rk, err := secrets.BackupRepoKey(k, *tenant, *volume)
		if err != nil {
			return fail(err)
		}
		fmt.Printf("repository key %s for volume %s in tenant %s\n", secrets.BackupKeyID(rk), *volume, *tenant)
		clear(rk)
	}
	if *store {
		rk, err := secrets.BackupStoreKey(k)
		if err != nil {
			return fail(err)
		}
		fmt.Printf("repository key %s for the store's own repository\n", secrets.BackupKeyID(rk))
		clear(rk)
	}
	if *dir == "" {
		return exitOK
	}
	b, err := os.ReadFile(filepath.Join(*dir, secrets.FileName))
	if err != nil {
		return fail(fmt.Errorf("%s holds no readable %s: no store's key to compare with", *dir, secrets.FileName))
	}
	var head struct {
		KeyID string `json:"key_id"`
	}
	if json.Unmarshal(b, &head) != nil || head.KeyID == "" {
		return fail(fmt.Errorf("%s/%s names no key", *dir, secrets.FileName))
	}
	if head.KeyID != id {
		fmt.Printf("the store at %s is sealed under key %s, and this file is key %s: not the store's key\n", *dir, head.KeyID, id)
		return exitError
	}
	if _, err := secrets.OpenSealed(b, k); err != nil {
		fmt.Printf("the store at %s names key %s, and this file does not open it: not the store's key\n", *dir, head.KeyID)
		return exitError
	}
	fmt.Printf("the store at %s is sealed under key %s: this file is that key, and opens it\n", *dir, id)
	return exitOK
}

// tags is a repeated --tag.
type tags []string

func (t *tags) String() string     { return strings.Join(*t, ",") }
func (t *tags) Set(s string) error { *t = append(*t, s); return nil }

// runBackupTry is `nextgen backup try`.
func runBackupTry(args []string) int {
	fs := flag.NewFlagSet("backup try", flag.ContinueOnError)
	bin := fs.String("restic", "", "the restic binary (default: restic on PATH)")
	repo := fs.String("repo", "", "the repository's address: https://host/path, or http:// to this machine")
	cred := fs.String("credential", "", "a file of one line, USER:PASSWORD, readable by its owner only: the target's credential")
	key := fs.String("secret-key", "", "the root key's file")
	tenant := fs.String("tenant", "", "the volume's tenant path")
	volume := fs.String("volume", "", "the volume's name")
	store := fs.Bool("store", false, "the store's own repository, in place of a volume's")
	cacert := fs.String("cacert", "", "the certificate authority of a target with a private one")
	cache := fs.String("cache", "", "restic's cache directory")
	timeout := fs.Duration("timeout", 10*time.Minute, "stop restic after this long: it waits without end on a silent target")
	dir := fs.String("dir", "", "push: the directory to back up")
	var tg tags
	fs.Var(&tg, "tag", "push: a tag, repeated")
	id := fs.String("id", "", "restore: the backup's identifier")
	to := fs.String("to", "", "restore: an empty directory to restore into")
	keep := fs.Int("keep", 0, "prune: how many of the newest backups to keep")
	usage := func() int { fmt.Fprintln(os.Stderr, "usage: nextgen", backupTryUsage); return exitError }
	if len(args) < 1 {
		return usage()
	}
	op := args[0]
	if pos, err := cli.Parse(fs, args[1:]); err != nil || len(pos) != 0 || *repo == "" || *cred == "" || *key == "" ||
		(*store == (*tenant != "")) || (*tenant == "") != (*volume == "") {
		return usage()
	}
	fail := func(err error) int { fmt.Fprintf(os.Stderr, "nextgen backup try %s: %v\n", op, err); return exitError }
	user, pass, err := readCredential(*cred)
	if err != nil {
		return fail(err)
	}
	k, _, err := readRootKey(*key)
	if err != nil {
		return fail(err)
	}
	var rk []byte
	if *store {
		rk, err = secrets.BackupStoreKey(k)
	} else {
		rk, err = secrets.BackupRepoKey(k, *tenant, *volume)
	}
	clear(k)
	if err != nil {
		return fail(err)
	}
	defer clear(rk)
	tool, err := restic.Find(*bin)
	if err != nil {
		return fail(err)
	}
	c := &restic.Client{Tool: tool, Repo: restic.Repo{Address: *repo, Username: user, Password: pass, Key: rk, CACert: *cacert, CacheDir: *cache}}
	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	switch op {
	case "init":
		made, err := c.Ensure(ctx)
		if err != nil {
			return fail(err)
		}
		if made {
			fmt.Printf("made the repository (restic %s)\n", tool.Version)
		} else {
			fmt.Printf("the repository is there and opens under this key (restic %s)\n", tool.Version)
		}
	case "push":
		if *dir == "" {
			return usage()
		}
		s, err := c.Backup(ctx, *dir, tg)
		if err != nil {
			return fail(err)
		}
		fmt.Printf("pushed %s: %d bytes added, %d bytes read, %d files new, %d changed, %d unchanged, %.1f s\n",
			s.ID, s.BytesAdded, s.BytesProcessed, s.FilesNew, s.FilesChanged, s.FilesUnmodified, s.Seconds)
	case "list":
		ss, err := c.Snapshots(ctx)
		if err != nil {
			return fail(err)
		}
		for _, s := range ss {
			fmt.Printf("%s %s host=%s tags=%s\n", s.ID, s.Time.UTC().Format(time.RFC3339), s.Host, strings.Join(s.Tags, ","))
		}
		fmt.Printf("%d backups\n", len(ss))
	case "restore":
		if *id == "" || *to == "" {
			return usage()
		}
		if err := c.Restore(ctx, *id, *to); err != nil {
			return fail(err)
		}
		fmt.Printf("restored %s, every file checked by restic\n", *id)
	case "unlock":
		if err := c.Unlock(ctx); err != nil {
			return fail(err)
		}
		fmt.Println("stale locks removed")
	case "prune":
		if *keep < 1 {
			return usage()
		}
		if err := c.Forget(ctx, *keep); err != nil {
			return fail(err)
		}
		fmt.Printf("kept the newest %d backups and pruned the rest\n", *keep)
	default:
		return usage()
	}
	return exitOK
}

// readCredential reads USER:PASSWORD from a file readable by its owner only. The file's
// name is said in a refusal; its contents never are.
func readCredential(path string) (user, pass string, err error) {
	fi, err := os.Lstat(path)
	if err != nil || !fi.Mode().IsRegular() {
		return "", "", fmt.Errorf("--credential %s is not a regular file", path)
	}
	if fi.Mode().Perm()&0o077 != 0 {
		return "", "", fmt.Errorf("--credential %s has mode %04o; it must be readable by its owner only (chmod 600)", path, fi.Mode().Perm())
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return "", "", fmt.Errorf("--credential %s could not be read", path)
	}
	user, pass, ok := strings.Cut(strings.TrimSpace(string(b)), ":")
	if !ok || user == "" || pass == "" || strings.ContainsAny(user+pass, "\n\r") {
		return "", "", fmt.Errorf("--credential %s is not one line USER:PASSWORD", path)
	}
	return user, pass, nil
}
