//go:build linux

package main

// `nextgen agent restore` makes one volume on this node from a backup, with the code the agent
// runs for a restore order (internal/agent/agent, restore.go), and needs no control plane
// (plans/lose-the-machine.md, L5). It is root's command on the node.
//
// The volume is named as the Assign names it ("home/pg-data": the volume pg-data in the tenant
// root/home), and its repository key is derived here from the root key's file by that path and
// name, as `agent backup` derives it. The new logical volume is ngv-ID, with --id or a new
// identity, labelled with the name once the restore has finished; it is left unmounted. A store
// that declares the volume adopts it by its label (--adopt-volume NAME), or by its identity. The
// credential is read from a file of one line, USER:PASSWORD; neither it nor any key is written,
// logged or printed.

import (
	"flag"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	nodeagent "github.com/oldsj/k8s-nextgen/internal/agent/agent"
	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/restic"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

func agentRestore(args []string) int {
	fs := flag.NewFlagSet("agent restore", flag.ContinueOnError)
	vg := fs.String("volume-group", "", "the LVM volume group that holds this node's Pinned volumes")
	vol := fs.String("volume", "", "the volume's name as the Assign gives it, such as home/pg-data")
	size := fs.String("size", "", "the logical volume's size: bytes, or with Ki, Mi or Gi")
	idf := fs.String("id", "", "the volume's identity (default: a new one)")
	repo := fs.String("repo", "", "the volume's repository: https://host/path, or http:// to this machine")
	cred := fs.String("credential", "", "a file of one line, USER:PASSWORD, readable by its owner only: the target's credential")
	key := fs.String("secret-key", "", "the root key's file: the volume's repository key is derived from it")
	backup := fs.String("backup", "newest", "the backup's identifier, or newest")
	owner := fs.String("owner", "", "UID:GID that owns the data directory when the backup recorded no owner for it (default root)")
	dir := fs.String("dir", "/var/lib/nextgen/agent", "the agent's state directory: the run's record, the node's backup lock, restic's cache")
	bin := fs.String("restic", "", "the restic binary (default: restic on PATH)")
	cacert := fs.String("cacert", "", "the certificate authority of a target with a private one")
	timeout := fs.Duration("timeout", 6*time.Hour, "stop restic after this long: it waits without end on a silent target")
	usage := func() int { fmt.Fprintln(os.Stderr, "usage: nextgen "+agentRestoreUsageText); return exitError }
	if pos, err := cli.Parse(fs, args); err != nil || len(pos) != 0 || *vg == "" || *vol == "" || *size == "" || *repo == "" || *cred == "" || *key == "" {
		return usage()
	}
	fail := func(err error) int { fmt.Fprintln(os.Stderr, "nextgen agent restore:", err); return exitError }
	if os.Geteuid() != 0 {
		return fail(fmt.Errorf("runs as root"))
	}
	n, err := restoreSize(*size)
	if err != nil {
		return fail(err)
	}
	id := ident.New()
	if *idf != "" {
		if id, err = ident.Parse(*idf); err != nil {
			return fail(fmt.Errorf("--id: %v", err))
		}
	}
	uid, gid := -1, -1
	if *owner != "" {
		u, g, ok := nodeproto.ParseUser(*owner)
		if !ok {
			return fail(fmt.Errorf("--owner %s is not UID:GID", *owner))
		}
		uid, gid = u, g
	}
	user, pass, err := readCredential(*cred)
	if err != nil {
		return fail(err)
	}
	root, _, err := readRootKey(*key)
	if err != nil {
		return fail(err)
	}
	tenant := kinds.RootTenant
	if d := path.Dir(*vol); d != "." {
		tenant += "/" + d
	}
	rk, err := secrets.BackupRepoKey(root, tenant, path.Base(*vol))
	clear(root)
	if err != nil {
		return fail(err)
	}
	defer clear(rk)
	if err := os.MkdirAll(*dir, 0o700); err != nil {
		return fail(err)
	}
	logw, err := os.OpenFile(*dir+"/log", os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return fail(err)
	}
	defer logw.Close()
	logf := func(format string, a ...any) { fmt.Fprintf(logw, "agent restore: "+format+"\n", a...) }
	mnt := filepath.Join(*dir, "restore-by-hand", id.String())
	r := nodeagent.RunRestore(nodeagent.RestoreJob{Dir: *dir, ByHand: true, VG: *vg, Volume: id, Name: *vol, Size: n, Run: ident.New(),
		Repo:   restic.Repo{Address: *repo, Username: user, Password: pass, Key: rk, CACert: *cacert},
		Backup: *backup, Mount: mnt, UID: uid, GID: gid, Claimed: map[string]bool{}, Attached: map[string]bool{},
		Restic: *bin, Timeout: *timeout, Logf: logf})
	if r.State != "done" {
		fmt.Fprintf(os.Stderr, "nextgen agent restore: run %s of %s failed: %s\n", r.Run, *vol, r.Error)
		return exitError
	}
	if err := volume.Unmount(mnt); err != nil {
		return fail(fmt.Errorf("the volume is made and labelled, and unmounting it from %s failed: %v", mnt, err))
	}
	os.Remove(mnt)
	fmt.Printf("run %s of %s: done: made %s/%s%s from backup %s taken %s by store %s, %d bytes restored and checked\n",
		r.Run, *vol, *vg, volume.Prefix, id, r.Backup, r.TakenAt, r.Store, r.SizeBytes)
	return exitOK
}

// restoreSize reads bytes, or a number with Ki, Mi or Gi.
func restoreSize(s string) (int64, error) {
	mul := int64(1)
	for suf, m := range map[string]int64{"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30} {
		if strings.HasSuffix(s, suf) {
			s, mul = strings.TrimSuffix(s, suf), m
		}
	}
	n, err := strconv.ParseInt(s, 10, 64)
	if err != nil || n <= 0 {
		return 0, fmt.Errorf("--size %s is not a size", s)
	}
	return n * mul, nil
}
