//go:build linux

package main

// `nextgen agent backup` runs one backup of one of this node's volumes, with the code the agent
// runs for an order (internal/agent/agent, backup.go), and needs no control plane
// (plans/lose-the-machine.md, "Between L1 and L3"). It is root's command on the node.
//
// The volume is named by its label ("home/pg-data") or its identity. The volume's repository key
// is derived here from the root key's file, by the tenant's path and the volume's name read from
// the label ("home/pg-data" is the volume pg-data in the tenant root/home), as the control plane
// derives the key it sends in an order. The credential is read from a file of one line,
// USER:PASSWORD, readable by its owner only. Neither the credential nor any key is written, logged
// or printed; restic is given them down pipes.

import (
	"flag"
	"fmt"
	"os"
	"path"
	"time"

	nodeagent "github.com/oldsj/k8s-nextgen/internal/agent/agent"
	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/restic"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

const agentBackupUsage = agentBackupUsageText

func agentBackup(args []string) int {
	fs := flag.NewFlagSet("agent backup", flag.ContinueOnError)
	vg := fs.String("volume-group", "", "the LVM volume group that holds this node's Pinned volumes")
	vol := fs.String("volume", "", "the volume: its label, such as home/pg-data, or its identity")
	repo := fs.String("repo", "", "the volume's repository: https://host/path, or http:// to this machine")
	cred := fs.String("credential", "", "a file of one line, USER:PASSWORD, readable by its owner only: the target's credential")
	key := fs.String("secret-key", "", "the root key's file: the volume's repository key is derived from it")
	store := fs.String("store", "", "the identity of the store the backup is tagged with (default none)")
	dir := fs.String("dir", "/var/lib/nextgen/agent", "the agent's state directory: the run's record, the node's backup lock, restic's cache")
	bin := fs.String("restic", "", "the restic binary (default: restic on PATH)")
	cacert := fs.String("cacert", "", "the certificate authority of a target with a private one")
	timeout := fs.Duration("timeout", time.Hour, "stop restic after this long: it waits without end on a silent target")
	usage := func() int { fmt.Fprintln(os.Stderr, "usage: nextgen "+agentBackupUsage); return exitError }
	if pos, err := cli.Parse(fs, args); err != nil || len(pos) != 0 || *vg == "" || *vol == "" || *repo == "" || *cred == "" || *key == "" {
		return usage()
	}
	fail := func(err error) int { fmt.Fprintln(os.Stderr, "nextgen agent backup:", err); return exitError }
	if os.Geteuid() != 0 {
		return fail(fmt.Errorf("runs as root"))
	}
	all, err := volume.LVM{VG: *vg}.Inventory()
	if err != nil {
		return fail(err)
	}
	var lv *volume.LV
	for i := range all {
		if !all[i].Aside && (all[i].ID == *vol || all[i].Name == *vol) {
			lv = &all[i]
		}
	}
	if lv == nil {
		return fail(fmt.Errorf("no volume %s in %s (nextgen agent volumes --volume-group %s lists them)", *vol, *vg, *vg))
	}
	if lv.Name == "" {
		return fail(fmt.Errorf("the volume %s is not labelled; the agent labels each volume when it makes it ready", lv.Path()))
	}
	id, err := ident.Parse(lv.ID)
	if err != nil {
		return fail(err)
	}
	user, pass, err := readCredential(*cred)
	if err != nil {
		return fail(err)
	}
	root, keyID, err := readRootKey(*key)
	if err != nil {
		return fail(err)
	}
	tenant := kinds.RootTenant
	if d := path.Dir(lv.Name); d != "." {
		tenant += "/" + d
	}
	rk, err := secrets.BackupRepoKey(root, tenant, path.Base(lv.Name))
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
	logf := func(format string, a ...any) { fmt.Fprintf(logw, "agent backup: "+format+"\n", a...) }
	r := nodeagent.RunBackup(nodeagent.BackupJob{Dir: *dir, ByHand: true, VG: *vg, Volume: id, Name: lv.Name, Run: ident.New(),
		Repo:  restic.Repo{Address: *repo, Username: user, Password: pass, Key: rk, CACert: *cacert},
		Store: *store, KeyID: keyID, Restic: *bin, Timeout: *timeout, Logf: logf})
	if r.State != "done" {
		fmt.Fprintf(os.Stderr, "nextgen agent backup: run %s of %s failed: %s\n", r.Run, lv.Name, r.Error)
		return exitError
	}
	fmt.Printf("run %s of %s: done: backup %s taken %s, %d bytes added, %d backups listed at the target\n",
		r.Run, lv.Name, r.Backup, r.TakenAt, r.SizeBytes, r.Listed)
	return exitOK
}
