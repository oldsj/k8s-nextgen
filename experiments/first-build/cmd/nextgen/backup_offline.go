package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/restic"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// What a person runs with no cluster (plans/lose-the-machine.md, slice L7). Each command is
// given the target, a credential and the root key's file, and needs no server:
//
//   - `nextgen backup list` prints each repository's backups, a volume's by tenant path and
//     name and the store's own, with times and sizes.
//   - `nextgen backup status --max-age D` prints the newest backup of each and its age, and
//     exits 1 when any is older than D, has none, or could not be read: a check that runs on
//     another machine and covers a control plane that is down.
//   - `nextgen backup prune --keep N` forgets every backup but the newest N of each and prunes
//     what no backup uses. It needs a credential that may delete: the cluster's own may not
//     (decision 2). With --from-cluster it reads each volume's backup_keep from the cluster.
//   - `nextgen backup fetch --repo ... --id ID|newest --to D` restores one backup of one volume
//     into an empty directory. Without --repo the words go to the store's own fetch (L4).
//
// How a repository is named by tenant path and volume is L3's and L6's to fix. Until then the
// person gives each repository's address: --repo PATH/NAME=URL for a volume, --repo store=URL
// for the store's own, or a file of such lines (--repos). Each repository's key is derived
// from the root key by tenant path and name (internal/secrets), as the node derives it.
//
// The backup mode is dispatched in restore.go, which another slice holds; init puts these in
// front of it, as backup_restic.go does.
const backupOfflineUsage = "backup list|status|prune|fetch (--repo PATH/NAME=URL | --repo store=URL)... [--repos FILE] --credential FILE --secret-key FILE [--restic PATH] [--cacert FILE] [--cache D] [--timeout D] [status: --max-age D] [prune: --keep N | --from-cluster [--keep N] [--server URL [--authority PIN] | --dir D]] [fetch: one --repo, --id ID|newest --to D]"

func init() {
	prev := modes["backup"]
	modes["backup"] = mode{
		usage: prev.usage + "\n       nextgen " + backupOfflineUsage,
		run: func(args []string) int {
			if len(args) > 0 {
				switch args[0] {
				case "list", "status", "prune":
					return runBackupOffline(args[0], args[1:])
				case "fetch":
					if namesRepo(args[1:]) {
						return runBackupOffline("fetch", args[1:])
					}
				}
			}
			return prev.run(args)
		},
	}
}

// namesRepo says whether args give a repository by address: fetch with one is this file's.
func namesRepo(args []string) bool {
	for _, a := range args {
		for _, f := range []string{"--repo", "-repo", "--repos", "-repos"} {
			if a == f || strings.HasPrefix(a, f+"=") {
				return true
			}
		}
	}
	return false
}

// repoSpec is one repository a person names: a volume's, by tenant path and name, or the
// store's own.
type repoSpec struct {
	store        bool
	tenant, name string
	addr         string
}

func (r repoSpec) String() string {
	if r.store {
		return "the store's own"
	}
	return "volume " + r.tenant + "/" + r.name
}

// parseRepo reads PATH/NAME=URL or store=URL. A tenant path that does not start at root is
// under root, as everywhere else: the key is derived from the path from root, so "home" and
// "root/home" name one repository.
func parseRepo(s string) (repoSpec, error) {
	left, addr, ok := strings.Cut(strings.TrimSpace(s), "=")
	if !ok || addr == "" {
		return repoSpec{}, fmt.Errorf("--repo %q is not PATH/NAME=URL or store=URL", left)
	}
	if left == "store" {
		return repoSpec{store: true, addr: addr}, nil
	}
	i := strings.LastIndexByte(left, '/')
	if i <= 0 || i == len(left)-1 {
		return repoSpec{}, fmt.Errorf("--repo %q: give the volume as its tenant's path and its name, root/home/pg-data", left)
	}
	return repoSpec{tenant: cli.TenantPath(left[:i]), name: left[i+1:], addr: addr}, nil
}

type repoFlags []repoSpec

func (r *repoFlags) String() string { return fmt.Sprint(len(*r)) }
func (r *repoFlags) Set(s string) error {
	p, err := parseRepo(s)
	if err != nil {
		return err
	}
	*r = append(*r, p)
	return nil
}

// readRepos reads a file of --repo values, one to a line; blank lines and lines from # are
// skipped. It holds addresses, not credentials, and is read as it is.
func readRepos(path string, into *repoFlags) error {
	f, err := os.Open(path)
	if err != nil {
		return fmt.Errorf("--repos %s could not be read", path)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	n := 0
	for sc.Scan() {
		n++
		l := strings.TrimSpace(sc.Text())
		if l == "" || strings.HasPrefix(l, "#") {
			continue
		}
		if err := into.Set(l); err != nil {
			return fmt.Errorf("--repos %s line %d: %v", path, n, err)
		}
	}
	return sc.Err()
}

func runBackupOffline(op string, args []string) int {
	fs := flag.NewFlagSet("backup "+op, flag.ContinueOnError)
	var repos repoFlags
	fs.Var(&repos, "repo", "a repository: PATH/NAME=URL for a volume, store=URL for the store's own; repeated")
	reposFile := fs.String("repos", "", "a file of --repo values, one to a line")
	bin := fs.String("restic", "", "the restic binary (default: restic on PATH)")
	cred := fs.String("credential", "", "a file of one line, USER:PASSWORD, readable by its owner only: the target's credential")
	key := fs.String("secret-key", "", "the root key's file: the recovery key")
	cacert := fs.String("cacert", "", "the certificate authority of a target with a private one")
	cache := fs.String("cache", "", "restic's cache directory")
	timeout := fs.Duration("timeout", 5*time.Minute, "stop each run of restic after this long: it waits without end on a silent target")
	maxAge := fs.Duration("max-age", 0, "status: the oldest a newest backup may be")
	keep := fs.Int("keep", 0, "prune: how many of the newest backups of each repository to keep")
	fromCluster := fs.Bool("from-cluster", false, "prune: read each volume's backup_keep from the cluster")
	server := fs.String("server", "", "prune --from-cluster: the server's URL")
	authority := fs.String("authority", "", "prune --from-cluster: the cluster's authority pin")
	dir := fs.String("dir", "", "prune --from-cluster: the server's directory")
	id := fs.String("id", "", "fetch: the backup's identifier, or newest")
	to := fs.String("to", "", "fetch: an empty directory to restore into")
	usage := func(why string) int {
		if why != "" {
			fmt.Fprintf(os.Stderr, "nextgen backup %s: %s\n", op, why)
		}
		fmt.Fprintln(os.Stderr, "usage: nextgen", backupOfflineUsage)
		return exitError
	}
	pos, err := cli.Parse(fs, args)
	if err != nil {
		return usage(err.Error())
	}
	if len(pos) != 0 || *cred == "" || *key == "" {
		return usage("")
	}
	if *reposFile != "" {
		if err := readRepos(*reposFile, &repos); err != nil {
			return usage(err.Error())
		}
	}
	if len(repos) == 0 {
		return usage("name at least one repository with --repo or --repos")
	}
	seen := map[string]bool{}
	for _, r := range repos {
		if seen[r.String()] {
			return usage(r.String() + " is named twice")
		}
		seen[r.String()] = true
	}
	switch op {
	case "status":
		if *maxAge <= 0 {
			return usage("status needs --max-age")
		}
	case "prune":
		if *keep < 0 || (*keep == 0 && !*fromCluster) {
			return usage("prune needs --keep N (at least 1), or --from-cluster")
		}
		if !*fromCluster && (*server != "" || *dir != "" || *authority != "") {
			return usage("--server, --authority and --dir are for --from-cluster")
		}
	case "fetch":
		if len(repos) != 1 || *id == "" || *to == "" {
			return usage("fetch takes one --repo, --id and --to")
		}
	}
	fail := func(err error) int { fmt.Fprintf(os.Stderr, "nextgen backup %s: %v\n", op, err); return exitError }
	user, pass, err := readCredential(*cred)
	if err != nil {
		return fail(err)
	}
	root, _, err := readRootKey(*key)
	if err != nil {
		return fail(err)
	}
	defer clear(root)
	tool, err := restic.Find(*bin)
	if err != nil {
		return fail(err)
	}
	// client is the client of one repository, under its own key. The caller clears the key.
	client := func(r repoSpec) (*restic.Client, error) {
		var rk []byte
		var err error
		if r.store {
			rk, err = secrets.BackupStoreKey(root)
		} else {
			rk, err = secrets.BackupRepoKey(root, r.tenant, r.name)
		}
		if err != nil {
			return nil, err
		}
		return &restic.Client{Tool: tool, Repo: restic.Repo{Address: r.addr, Username: user, Password: pass, Key: rk, CACert: *cacert, CacheDir: *cache}}, nil
	}
	o := offline{repos: repos, client: client, timeout: *timeout, now: time.Now()}
	switch op {
	case "list":
		return o.list()
	case "status":
		return o.status(*maxAge)
	case "prune":
		keeps := map[string]int{}
		if *fromCluster {
			var err error
			if keeps, err = clusterKeeps(repos, *server, *authority, *dir); err != nil {
				return fail(err)
			}
		}
		return o.prune(*keep, keeps)
	case "fetch":
		return o.fetch(*id, *to)
	}
	return usage("")
}

type offline struct {
	repos   []repoSpec
	client  func(repoSpec) (*restic.Client, error)
	timeout time.Duration
	now     time.Time
}

// each runs f on each repository's client, under its own deadline, and clears its key after.
func (o offline) each(f func(r repoSpec, c *restic.Client, ctx context.Context) error) (failed int) {
	for _, r := range o.repos {
		c, err := o.client(r)
		if err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), o.timeout)
			err = f(r, c, ctx)
			cancel()
			clear(c.Repo.Key)
		}
		if err != nil {
			fmt.Printf("%s: %v\n", r, err)
			failed++
		}
	}
	return failed
}

// noRepo says whether err is the target holding no repository at the address: a volume never
// backed up there, or an address that names none.
func noRepo(err error) bool {
	var e *restic.Error
	return errors.As(err, &e) && e.Kind == restic.KindNoRepo
}

func age(d time.Duration) string {
	if d < 0 {
		return "in the future by " + (-d).Round(time.Second).String() + " (the clocks differ)"
	}
	return d.Round(time.Second).String() + " old"
}

func size(n int64) string {
	const mib = 1 << 20
	if n >= mib {
		return fmt.Sprintf("%d bytes (%.1f MiB)", n, float64(n)/mib)
	}
	return fmt.Sprintf("%d bytes", n)
}

func backupShort(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

// list prints each repository's backups, oldest first. A repository that is not there is
// listed as never backed up; one that could not be read is said, and makes the exit 1.
func (o offline) list() int {
	total := 0
	failed := o.each(func(r repoSpec, c *restic.Client, ctx context.Context) error {
		ss, err := c.Snapshots(ctx)
		if noRepo(err) {
			fmt.Printf("%s: no backups: the target holds no repository at its address\n", r)
			return nil
		}
		if err != nil {
			return err
		}
		n, _ := restic.Newest(ss)
		if len(ss) == 0 {
			fmt.Printf("%s: no backups\n", r)
			return nil
		}
		fmt.Printf("%s: %d backups, the newest %s taken %s, %s\n", r, len(ss), backupShort(n.ID), n.Time.UTC().Format(time.RFC3339), age(o.now.Sub(n.Time)))
		for _, s := range ss {
			sz, err := c.SnapshotSize(ctx, s)
			if err != nil {
				return err
			}
			fmt.Printf("  %s %s %s tags=%s\n", backupShort(s.ID), s.Time.UTC().Format(time.RFC3339), size(sz), strings.Join(s.Tags, ","))
		}
		total += len(ss)
		return nil
	})
	fmt.Printf("%d repositories, %d backups", len(o.repos), total)
	if failed > 0 {
		fmt.Printf(", %d could not be read\n", failed)
		return exitError
	}
	fmt.Println()
	return exitOK
}

// status prints the newest backup of each repository and its age. It exits 1 when any newest
// is older than maxAge, when any has no backup, and when any could not be read: each is a
// backup that may have stopped, and is named.
func (o offline) status(maxAge time.Duration) int {
	var bad []string
	failed := o.each(func(r repoSpec, c *restic.Client, ctx context.Context) error {
		ss, err := c.Snapshots(ctx)
		if noRepo(err) {
			ss, err = nil, nil
		}
		if err != nil {
			return err
		}
		n, ok := restic.Newest(ss)
		switch {
		case !ok:
			fmt.Printf("STALE %s: no backup at the target\n", r)
			bad = append(bad, r.String())
		case o.now.Sub(n.Time) > maxAge:
			fmt.Printf("STALE %s: the newest backup %s was taken %s, %s, over --max-age %s\n", r, backupShort(n.ID), n.Time.UTC().Format(time.RFC3339), age(o.now.Sub(n.Time)), maxAge)
			bad = append(bad, r.String())
		default:
			fmt.Printf("ok %s: the newest backup %s was taken %s, %s\n", r, backupShort(n.ID), n.Time.UTC().Format(time.RFC3339), age(o.now.Sub(n.Time)))
		}
		return nil
	})
	if failed > 0 || len(bad) > 0 {
		fmt.Printf("%d of %d stale or unread", failed+len(bad), len(o.repos))
		if len(bad) > 0 {
			fmt.Printf(": stale %s", strings.Join(bad, ", "))
		}
		fmt.Println()
		return exitError
	}
	fmt.Printf("all %d have a backup newer than %s\n", len(o.repos), maxAge)
	return exitOK
}

// prune keeps the newest keep backups of each repository (keeps[r.String()] where the cluster
// gave one) and forgets and prunes the rest. It stops at the first refusal of a delete or of
// the credential: the next repositories would be refused the same way, each after restic's
// retries. Afterwards it lists the repository again and checks that its newest backup stays.
func (o offline) prune(keep int, keeps map[string]int) int {
	stop := false
	failed := 0
	for _, r := range o.repos {
		if stop {
			fmt.Printf("%s: not tried\n", r)
			continue
		}
		k, ok := keeps[r.String()]
		if !ok {
			k = keep
		}
		if k < 1 {
			fmt.Printf("%s: left as it is: the cluster gave no backup_keep and no --keep was given\n", r)
			continue
		}
		c, err := o.client(r)
		if err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), o.timeout)
			err = o.pruneOne(ctx, r, c, k)
			cancel()
			clear(c.Repo.Key)
		}
		if err != nil {
			fmt.Printf("%s: %v\n", r, err)
			failed++
			var e *restic.Error
			if errors.As(err, &e) && (e.Kind == restic.KindRefused || e.Kind == restic.KindCredential) {
				fmt.Println("the target refused a delete under this credential: give one that may delete; nothing more was tried")
				stop = true
			}
		}
	}
	if failed > 0 {
		return exitError
	}
	return exitOK
}

func (o offline) pruneOne(ctx context.Context, r repoSpec, c *restic.Client, keep int) error {
	before, err := c.Snapshots(ctx)
	if noRepo(err) {
		fmt.Printf("%s: no backups: the target holds no repository at its address\n", r)
		return nil
	}
	if err != nil {
		return err
	}
	newest, ok := restic.Newest(before)
	if len(before) <= keep {
		fmt.Printf("%s: %d backups, keep %d: nothing to forget\n", r, len(before), keep)
		return nil
	}
	if err := c.Forget(ctx, keep); err != nil {
		return err
	}
	after, err := c.Snapshots(ctx)
	if err != nil {
		return err
	}
	n2, _ := restic.Newest(after)
	if !ok || n2.ID != newest.ID || len(after) != keep {
		return fmt.Errorf("after the prune the repository holds %d backups, newest %s; wanted %d, newest %s", len(after), backupShort(n2.ID), keep, backupShort(newest.ID))
	}
	fmt.Printf("%s: kept the newest %d of %d backups, the newest %s taken %s; forgot %d and pruned what they alone used\n",
		r, keep, len(before), backupShort(newest.ID), newest.Time.UTC().Format(time.RFC3339), len(before)-keep)
	return nil
}

// fetch restores one backup of the one repository into an empty directory, with restic's check
// of every file it writes.
func (o offline) fetch(id, to string) int {
	failed := o.each(func(r repoSpec, c *restic.Client, ctx context.Context) error {
		want := id
		ss, err := c.Snapshots(ctx)
		if err != nil {
			return err
		}
		if id == "newest" {
			n, ok := restic.Newest(ss)
			if !ok {
				return fmt.Errorf("no backup at the target")
			}
			want = n.ID
		}
		// Which store wrote it ("Build log: losefix"), so that a person sees whose backup it is.
		by := "which the target does not list by that identifier"
		for _, s := range ss {
			if strings.HasPrefix(s.ID, want) {
				by = writtenBy(s)
			}
		}
		if err := c.Restore(ctx, want, to); err != nil {
			return err
		}
		fmt.Printf("%s: restored backup %s, %s, into %s, every file checked by restic\n", r, backupShort(want), by, to)
		return nil
	})
	if failed > 0 {
		return exitError
	}
	return exitOK
}

// clusterKeeps reads each volume's backup_keep from the cluster, before anything is deleted, by
// the same read `nextgen get volume NAME --tenant T --field backup_keep` makes. A volume the
// cluster does not hold is left out, and --keep applies to it. Any other failure stops the
// prune.
func clusterKeeps(repos []repoSpec, server, authority, dir string) (map[string]int, error) {
	out := map[string]int{}
	oldOut, oldErr := cli.Out, cli.Err
	// The CLI takes NEXTGEN_TOKEN out of the environment at its first read, so that no child
	// inherits it; each read here is one, so it is put back for each and taken out after. No
	// child of this process inherits the environment: restic's is built (internal/restic).
	tok, hasTok := os.LookupEnv("NEXTGEN_TOKEN")
	defer func() {
		cli.Out, cli.Err = oldOut, oldErr
		os.Unsetenv("NEXTGEN_TOKEN")
	}()
	for _, r := range repos {
		if r.store {
			continue
		}
		if hasTok {
			os.Setenv("NEXTGEN_TOKEN", tok)
		}
		var o, e bytes.Buffer
		cli.Out, cli.Err = &o, &e
		args := []string{"volume", r.name, "--tenant", r.tenant, "--field", "backup_keep"}
		for _, f := range [][2]string{{"--server", server}, {"--authority", authority}, {"--dir", dir}} {
			if f[1] != "" {
				args = append(args, f[0], f[1])
			}
		}
		code := cli.Get(args)
		msg := strings.TrimSpace(e.String())
		if code != cli.ExitOK {
			// The store's "not found", for the volume or its tenant (HTTP 404, the CLI's exit
			// 1); a connection that failed is exit 4 and stops the prune.
			if code == cli.ExitError && strings.Contains(msg, "not found") {
				fmt.Printf("%s: not in the cluster; --keep applies\n", r)
				continue
			}
			return nil, fmt.Errorf("reading %s's backup_keep from the cluster: %s", r, firstLine(msg))
		}
		n, err := strconv.Atoi(strings.TrimSpace(o.String()))
		if err != nil || n < 1 {
			return nil, fmt.Errorf("the cluster gave %s backup_keep %q", r, strings.TrimSpace(o.String()))
		}
		fmt.Printf("%s: backup_keep %d, from the cluster\n", r, n)
		out[r.String()] = n
	}
	return out, nil
}

func firstLine(s string) string {
	l, _, _ := strings.Cut(s, "\n")
	return l
}
