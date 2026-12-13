package cli

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/restic"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// Backups pointed at storage with one command, and a volume's backups listed with no address,
// repository or key file given (plans/one-application.md, decision 5, slice B). Both run as
// root on the node: the root key and the target's credential are there.
//
// `backup target set` does, for a running install, what scripts/home-trial/backup-target.sh
// enable does from a laptop, and writes the same things in the same places, so an install that
// script set up reads the same after it: the secret backup-target in the root tenant (username,
// password), the backup_target default there, and for the store's own backup the files
// backup.cred and backup-ca.pem and three lines of backup.env in the install's folder. The
// credential is read from its file and goes only to the secret's request body and to
// backup.cred: never to an argument, an output or a log.
const (
	BackupTargetUsage = "backup target set --address URL --credential FILE [--ca FILE] [--no-check]   (as root on the node; FILE is one line, USER:PASSWORD, mode 0600)"
	BackupListUsage   = "backup list [--volume NAME] [--tenant T] [--all]   (as root on the node: the target, its credential and the keys are the install's own)"
)

const (
	targetSecret = "backup-target" // the name backup-target.sh and lose-the-machine.sh use
	installDir   = "/etc/nextgen"
)

// BackupTarget runs `backup target set`.
func BackupTarget(args []string) int {
	if len(args) == 0 || args[0] != "set" {
		return usageErr("backup target", "usage: nextgen "+BackupTargetUsage)
	}
	fs := flag.NewFlagSet("backup target set", flag.ContinueOnError)
	address := fs.String("address", "", "the target: restic's REST server, https://HOST[:PORT]/PATH")
	credential := fs.String("credential", "", "a file of one line, USER:PASSWORD, mode 0600: what the cluster writes with")
	ca := fs.String("ca", "", "the certificate authority of a target with a private certificate, as PEM")
	noCheck := fs.Bool("no-check", false, "do not try the target from this machine first (for a target that is not up yet)")
	etc := fs.String("etc", installDir, "the install's settings folder")
	cf := connFlags(fs)
	pos, err := Parse(fs, args[1:])
	if err != nil || len(pos) != 0 || *address == "" || *credential == "" {
		return usageErr("backup target set", "usage: nextgen "+BackupTargetUsage)
	}
	refuse := func(format string, a ...any) int {
		fmt.Fprintf(Err, "nextgen backup target set: "+format+"; nothing was changed\n", a...)
		return ExitError
	}

	// The address, as admission will read it (R0903), and the store's repository beside the
	// volumes' (backup-target.sh: ADDRESS/store).
	u, err := url.Parse(*address)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Opaque != "" || u.RawQuery != "" || u.Fragment != "" {
		return refuse("--address %q is not https://HOST[:PORT]/PATH with no user or password in it", *address)
	}
	addr := strings.TrimRight(u.String(), "/")
	storeRepo := addr + "/store"

	// A target on this machine is refused before anything else is read (B.4).
	if own, local, err := onThisMachine(u.Hostname()); err != nil && !*noCheck {
		return refuse("%s does not resolve on this machine (%v), so neither this machine nor its node can reach it; give a name it resolves, or an address", u.Hostname(), err)
	} else if local {
		return refuse("the target %s is on this machine (%s is this machine's own): a backup kept on the cluster's own machine is lost with the machine, and outliving the machine is what a backup is for. Give storage on another machine", addr, own)
	}

	user, pass, err := readTargetCredential(*credential)
	if err != nil {
		return refuse("%v", err)
	}
	var caPEM []byte
	if *ca != "" {
		if caPEM, err = os.ReadFile(*ca); err != nil {
			return refuse("--ca %s could not be read", *ca)
		}
		if !x509.NewCertPool().AppendCertsFromPEM(caPEM) {
			return refuse("--ca %s holds no certificate in PEM", *ca)
		}
	}

	// The install: its settings, and restic, which the store's backup and every volume's run.
	serverEnv, err := readSettings(filepath.Join(*etc, "server.env"))
	if err != nil {
		return refuse("no install here: %s/server.env could not be read (run this as root on the node)", *etc)
	}
	backupEnvPath := filepath.Join(*etc, "backup.env")
	backupEnv, err := readSettings(backupEnvPath)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return refuse("%s could not be read", backupEnvPath)
	}
	if _, err := restic.Find(backupEnv["NEXTGEN_RESTIC"]); err != nil {
		return refuse("%v: the store's own backup and every volume's run restic on this machine; install it (apt-get install restic), as install --backup does", err)
	}
	rootKey := serverEnv["NEXTGEN_SECRET_KEY"]
	if rootKey == "" {
		rootKey = filepath.Join(*etc, "secrets.key")
	}

	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()

	// A target already declared elsewhere is not moved: its backups stay where they are, and a
	// second target is not built.
	declared := ""
	if o, err := c.Object(cx, "root", "backup_target", "default"); err == nil {
		declared, _ = Value(o, "address")
	} else if se := (*api.StatusError)(nil); !errors.As(err, &se) || se.Code != http.StatusNotFound {
		return fail(err)
	}
	if declared != "" && strings.TrimRight(declared, "/") != addr {
		return refuse("a backup target is declared already, at %s, and its backups are there: this command does not move them, and a second target is not built", declared)
	}

	if !*noCheck {
		if err := tryTarget(storeRepo, user, pass, caPEM); err != nil {
			return refuse("the target was tried from this machine: %v", err)
		}
		fmt.Fprintf(Out, "the target answers from this machine over HTTPS%s and takes the credential\n", map[bool]string{true: " under the authority given", false: ""}[caPEM != nil])
	}

	// The secret. Written when the target is new or the credential is not the one the store's
	// backup already holds; a secret keeps its earlier versions.
	credLine := user + ":" + pass + "\n"
	credPath := filepath.Join(*etc, "backup.cred")
	held, _ := os.ReadFile(credPath)
	sameCred := bytes.Equal(bytes.TrimSpace(held), []byte(strings.TrimSpace(credLine)))
	clear(held)
	if declared == "" || !sameCred {
		op := api.SecretOp{Op: "set", Set: secrets.SetRequest{Set: map[string][]byte{"username": []byte(user), "password": []byte(pass)}}}
		rep, err := c.Secret(cx, "root", targetSecret, op, false)
		for _, b := range op.Set.Set {
			clear(b)
		}
		if err != nil {
			fmt.Fprintln(Err, "nextgen backup target set: the secret was not written; nothing was changed")
			return fail(err)
		}
		if len(rep.Plan.Rejections) > 0 {
			PrintPlan(Out, "root", rep.Plan)
			fmt.Fprintln(Err, "nextgen backup target set: the secret was refused; nothing was changed")
			return ExitRejected
		}
		fmt.Fprintf(Out, "the secret %s in root: version %d, username and password from %s (the values are not printed)\n", targetSecret, rep.Version, *credential)
	} else {
		fmt.Fprintf(Out, "the secret %s in root: as it is; the credential is the one the store's backup holds\n", targetSecret)
	}

	// The target's plan, then the store's own settings, then the target.
	fields := map[string]json.RawMessage{}
	for k, v := range map[string]string{"protocol": "restic-rest", "address": addr, "credential": targetSecret, "ca": string(caPEM)} {
		fields[k], _ = json.Marshal(v)
	}
	cs := admission.Changeset{Changes: []admission.Change{{Op: "put", Kind: "backup_target", Name: "default", Fields: fields}}}
	pl, err := c.Plan(cx, admission.PlanRequest{Tenant: "root", Changeset: cs})
	if err != nil {
		fmt.Fprintln(Err, "nextgen backup target set: the target's plan was not read; the secret's version is written and nothing else")
		return fail(err)
	}
	PrintPlan(Out, "root", pl)
	if len(pl.Rejections) > 0 {
		fmt.Fprintln(Err, "nextgen backup target set: the target was refused (above); the secret's version is written and nothing else")
		return ExitRejected
	}

	changed, err := writeStoreBackupSettings(*etc, backupEnvPath, credPath, credLine, caPEM, storeRepo)
	if err != nil {
		fmt.Fprintf(Err, "nextgen backup target set: the store's own backup settings: %v; the secret's version is written, and the target is not declared\n", err)
		return ExitError
	}
	for _, l := range changed {
		fmt.Fprintln(Out, l)
	}

	res, err := c.Apply(cx, admission.ApplyRequest{Tenant: "root", Changeset: &cs})
	if err != nil {
		fmt.Fprintln(Err, "nextgen backup target set: the target was not declared; the secret and the store's own settings are written")
		return fail(err)
	}
	PrintResult(Out, res)

	fmt.Fprintf(Out, "backups go to %s: every volume that does not say backup: off is backed up there now, and then at its own period\n", addr)
	fmt.Fprintf(Out, "the store's own backup goes to %s at its next run, within the hour; systemctl start nextgen-backup.service runs it now\n", storeRepo)
	fmt.Fprintln(Out, "keep three things off this machine, for when it is lost:")
	fmt.Fprintf(Out, "  1. the root key, %s: without it no backup opens\n", rootKey)
	fmt.Fprintln(Out, "  2. your declarations: the files you applied")
	if *ca != "" {
		fmt.Fprintf(Out, "  3. the target's address, %s, its credential (the file %s) and its authority (the file %s)\n", addr, *credential, *ca)
	} else {
		fmt.Fprintf(Out, "  3. the target's address, %s, and its credential (the file %s)\n", addr, *credential)
	}
	return ExitOK
}

// writeStoreBackupSettings writes what the store's own backup reads (nextgen-backup.service):
// the credential file, the authority's file, and three lines of backup.env, every other line
// kept. Each file is written beside and renamed; backup.env as it was is kept beside it, as
// backup-target.sh keeps it. It returns one line for each file it changed.
func writeStoreBackupSettings(etc, envPath, credPath, credLine string, caPEM []byte, storeRepo string) ([]string, error) {
	var out []string
	put := func(path string, b []byte, mode os.FileMode, what string) error {
		if old, err := os.ReadFile(path); err == nil && bytes.Equal(old, b) {
			clear(old)
			if fi, err := os.Stat(path); err == nil && fi.Mode().Perm() == mode {
				return nil
			}
		}
		tmp := path + ".new"
		if err := os.WriteFile(tmp, b, mode); err != nil {
			return fmt.Errorf("%s could not be written", tmp)
		}
		if err := os.Chmod(tmp, mode); err != nil {
			return fmt.Errorf("%s could not be given mode %04o", tmp, mode)
		}
		if err := os.Rename(tmp, path); err != nil {
			return fmt.Errorf("%s could not be put in place", path)
		}
		out = append(out, fmt.Sprintf("wrote %s (mode %04o), %s", path, mode, what))
		return nil
	}
	cred := []byte(credLine)
	defer clear(cred)
	if err := put(credPath, cred, 0o600, "the credential the store's backup writes with"); err != nil {
		return out, err
	}
	caPath := ""
	if caPEM != nil {
		caPath = filepath.Join(etc, "backup-ca.pem")
		if err := put(caPath, caPEM, 0o644, "the target's authority"); err != nil {
			return out, err
		}
	}
	old, err := os.ReadFile(envPath)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return out, fmt.Errorf("%s could not be read", envPath)
	}
	want := [][2]string{{"NEXTGEN_BACKUP_REPO", storeRepo}, {"NEXTGEN_BACKUP_CREDENTIAL", credPath}, {"NEXTGEN_BACKUP_CA", caPath}}
	var lines []string
	seen := map[string]bool{}
	sc := bufio.NewScanner(bytes.NewReader(old))
	for sc.Scan() {
		l := sc.Text()
		k, _, _ := strings.Cut(l, "=")
		k = strings.TrimSpace(k)
		matched := false
		for _, w := range want {
			if k == w[0] {
				matched = true
				if !seen[k] {
					lines = append(lines, w[0]+"="+w[1])
					seen[k] = true
				}
			}
		}
		if !matched {
			lines = append(lines, l)
		}
	}
	for _, w := range want {
		if !seen[w[0]] {
			lines = append(lines, w[0]+"="+w[1])
		}
	}
	body := []byte(strings.Join(lines, "\n") + "\n")
	if !bytes.Equal(body, old) && len(old) > 0 {
		if err := os.WriteFile(envPath+".before-backup-target", old, 0o600); err != nil {
			return out, fmt.Errorf("%s.before-backup-target could not be written", envPath)
		}
	}
	if err := put(envPath, body, 0o600, "NEXTGEN_BACKUP_REPO "+storeRepo+", NEXTGEN_BACKUP_CREDENTIAL and NEXTGEN_BACKUP_CA for the store's own backup; its other lines kept"); err != nil {
		return out, err
	}
	return out, nil
}

// onThisMachine says whether host is this machine: a loopback or unspecified address, a name
// for this host, or a name or address that is one of this machine's interfaces' own. own is
// the address that matched.
func onThisMachine(host string) (own string, local bool, err error) {
	h := strings.ToLower(strings.TrimSuffix(host, "."))
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return host, true, nil
	}
	if hn, err := os.Hostname(); err == nil && strings.EqualFold(strings.TrimSuffix(hn, "."), h) {
		return host, true, nil
	}
	var ips []net.IP
	if ip := net.ParseIP(h); ip != nil {
		ips = []net.IP{ip}
	} else {
		cx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		as, err := net.DefaultResolver.LookupIPAddr(cx, h)
		if err != nil {
			return "", false, err
		}
		for _, a := range as {
			ips = append(ips, a.IP)
		}
	}
	var mine []net.IP
	if as, err := net.InterfaceAddrs(); err == nil {
		for _, a := range as {
			if n, ok := a.(*net.IPNet); ok {
				mine = append(mine, n.IP)
			}
		}
	}
	for _, ip := range ips {
		if ip.IsLoopback() || ip.IsUnspecified() {
			return ip.String(), true, nil
		}
		for _, m := range mine {
			if m.Equal(ip) {
				return ip.String(), true, nil
			}
		}
	}
	return "", false, nil
}

// tryTarget asks the target for the store's repository's config, as restic's REST server serves
// it, with the credential in the request's header: 200 (the repository is there) and 404 (not
// yet) say it answers and takes the credential. Nothing is written.
func tryTarget(repo, user, pass string, caPEM []byte) error {
	tc := &tls.Config{MinVersion: tls.VersionTLS12}
	if caPEM != nil {
		tc.RootCAs = x509.NewCertPool()
		tc.RootCAs.AppendCertsFromPEM(caPEM)
	}
	hc := &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{TLSClientConfig: tc, Proxy: nil}}
	req, err := http.NewRequest(http.MethodGet, repo+"/config", nil)
	if err != nil {
		return err
	}
	req.SetBasicAuth(user, pass)
	resp, err := hc.Do(req)
	if err != nil {
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return fmt.Errorf("it did not answer over HTTPS (%v)", err)
	}
	resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK, http.StatusNotFound:
		return nil
	case http.StatusUnauthorized:
		return fmt.Errorf("it refuses the credential (HTTP 401): the file's USER:PASSWORD is not one it knows")
	case http.StatusForbidden:
		return fmt.Errorf("it refuses this credential the address's path (HTTP 403): with private repositories the path's first part is the user, %s", user)
	}
	return fmt.Errorf("it answered HTTP %d, where restic's REST server answers 200 or 404", resp.StatusCode)
}

// readTargetCredential reads a file of one line, USER:PASSWORD, readable by its owner only, as
// `backup push` does.
func readTargetCredential(path string) (user, pass string, err error) {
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
	defer clear(b)
	user, pass, ok := strings.Cut(strings.TrimSpace(string(b)), ":")
	if !ok || user == "" || pass == "" || strings.ContainsAny(user+pass, "\n\r") {
		return "", "", fmt.Errorf("--credential %s is not one line USER:PASSWORD", path)
	}
	return user, pass, nil
}

// readSettings reads KEY=VALUE lines, as systemd's EnvironmentFile holds them; blank lines and
// lines from # are skipped, and the last of a key wins.
func readSettings(path string) (map[string]string, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return map[string]string{}, err
	}
	out := map[string]string{}
	for _, l := range strings.Split(string(b), "\n") {
		l = strings.TrimSpace(l)
		if l == "" || strings.HasPrefix(l, "#") {
			continue
		}
		if k, v, ok := strings.Cut(l, "="); ok {
			out[strings.TrimSpace(k)] = strings.Trim(strings.TrimSpace(v), `"`)
		}
	}
	return out, nil
}

// listRepo is one repository `backup list` reads.
type listRepo struct {
	label, addr string
	key         []byte
	volume      string // the volume's name in the tenant, "" for the store's own
}

// listedBackup is one volume's backup at the target, for the lines by set.
type listedBackup struct {
	volume string
	snap   restic.Snapshot
}

// listGroupsShown is how many lines by set `backup list` prints without --all.
const listGroupsShown = 24

// BackupList runs `backup list` with no repository named: the install's own target, credential
// and keys. With --volume it prints each backup of that volume, newest first, its identifier in
// full and when it was taken; without, one line for the store's own repository and one for each
// volume of the tenant, then the tenant's backups by backup set (release 13, slice L): one line
// for each set, by its tag set=SET at the target, with its time and each volume's identifier,
// and one for each backup taken alone, newest first. A backup the target holds and this store
// did not record (its volume_backup records name it nowhere) is marked: `volume restore`
// chooses only among the backups the store recorded, so it cannot choose it.
func BackupList(args []string) int {
	fs := flag.NewFlagSet("backup list", flag.ContinueOnError)
	volume := fs.String("volume", "", "the volume, by name in its tenant")
	tenant := fs.String("tenant", "", "the tenant's path (default: the credential's tenant)")
	all := fs.Bool("all", false, fmt.Sprintf("print every line by set, not the newest %d", listGroupsShown))
	etc := fs.String("etc", installDir, "the install's settings folder")
	timeout := fs.Duration("timeout", 2*time.Minute, "stop each run of restic after this long")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err == nil {
		err = cf.defaultTenant(tenant)
	}
	if err != nil || len(pos) != 0 || *tenant == "" {
		return usageErr("backup list", "usage: nextgen "+BackupListUsage)
	}
	stop := func(format string, a ...any) int {
		fmt.Fprintf(Err, "nextgen backup list: "+format+"\n", a...)
		return ExitError
	}
	serverEnv, err := readSettings(filepath.Join(*etc, "server.env"))
	if err != nil {
		return stop("no install here: %s/server.env could not be read (run this as root on the node)", *etc)
	}
	backupEnv, _ := readSettings(filepath.Join(*etc, "backup.env"))
	credPath := backupEnv["NEXTGEN_BACKUP_CREDENTIAL"]
	if credPath == "" {
		credPath = filepath.Join(*etc, "backup.cred")
	}
	keyPath := serverEnv["NEXTGEN_SECRET_KEY"]
	if keyPath == "" {
		keyPath = filepath.Join(*etc, "secrets.key")
	}
	t := TenantPath(*tenant)

	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	views := []api.VolumeView{}
	if *volume != "" {
		vv, err := c.ViewVolume(cx, t, *volume)
		if err != nil {
			return fail(err)
		}
		views = append(views, vv)
	} else {
		objs, err := c.Objects(cx, t, "volume")
		if err != nil {
			return fail(err)
		}
		for _, o := range objs {
			vv, err := c.ViewVolume(cx, t, o.Name)
			if err != nil {
				return fail(err)
			}
			views = append(views, vv)
		}
	}
	if len(views) > 0 && views[0].Target == nil {
		return stop("no backup target is declared, so no volume is backed up: nextgen backup target set points backups at storage")
	}

	user, pass, err := readTargetCredential(credPath)
	if err != nil {
		return stop("the target's credential on this machine: %v (nextgen backup target set writes it)", err)
	}
	kb, err := os.ReadFile(keyPath)
	if err != nil {
		return stop("the root key %s could not be read (run this as root on the node)", keyPath)
	}
	root, _, err := secrets.RootKey(kb)
	clear(kb)
	if err != nil {
		return stop("the root key %s is %v", keyPath, err)
	}
	defer clear(root)
	tool, err := restic.Find(backupEnv["NEXTGEN_RESTIC"])
	if err != nil {
		return stop("%v", err)
	}

	var repos []listRepo
	if *volume == "" {
		if sr := backupEnv["NEXTGEN_BACKUP_REPO"]; sr != "" {
			k, err := secrets.BackupStoreKey(root)
			if err != nil {
				return stop("%v", err)
			}
			repos = append(repos, listRepo{"the store's own", sr, k, ""})
		} else {
			fmt.Fprintln(Out, "the store's own: not backed up off this machine (no NEXTGEN_BACKUP_REPO in backup.env)")
		}
	}
	for _, vv := range views {
		if vv.Repository == "" {
			fmt.Fprintf(Out, "volume %s/%s: not backed up: no backup target is declared\n", vv.Tenant, vv.Name)
			continue
		}
		k, err := secrets.BackupRepoKey(root, vv.Tenant, vv.Name)
		if err != nil {
			return stop("%v", err)
		}
		label := "volume " + vv.Tenant + "/" + vv.Name
		if vv.Backup == "off" {
			label += " (says backup: off)"
		}
		repos = append(repos, listRepo{label, vv.Repository, k, vv.Name})
	}
	// What this store recorded of each volume's backups, of every identity of that name, with
	// the set each was taken in (newest_set).
	recs, err := c.Objects(cx, t, "volume_backup")
	if err != nil {
		return fail(err)
	}
	known := map[string][]rbackup{}
	vr := &volRestore{c: c, cx: cx, t: t}
	for _, vv := range views {
		if known[vv.Name], err = vr.recorded(vv.Name, recs); err != nil {
			return fail(err)
		}
	}
	var got []listedBackup
	if *volume == "" && len(views) == 0 {
		fmt.Fprintf(Out, "%s has no volumes\n", t)
	}

	caPath := backupEnv["NEXTGEN_BACKUP_CA"]
	now := time.Now()
	failed := 0
	for _, r := range repos {
		rc := &restic.Client{Tool: tool, Repo: restic.Repo{Address: r.addr, Username: user, Password: pass, Key: r.key, CACert: caPath}}
		rcx, rcancel := context.WithTimeout(cx, *timeout)
		ss, err := rc.Snapshots(rcx)
		rcancel()
		clear(r.key)
		var re *restic.Error
		switch {
		case errors.As(err, &re) && re.Kind == restic.KindNoRepo:
			fmt.Fprintf(Out, "%s: no backups yet: the target holds no repository for it\n", r.label)
			continue
		case err != nil:
			fmt.Fprintf(Out, "%s: could not be listed: %v\n", r.label, err)
			failed++
			continue
		}
		sort.SliceStable(ss, func(i, j int) bool { return ss[i].Time.After(ss[j].Time) })
		if len(ss) == 0 {
			fmt.Fprintf(Out, "%s: no backups yet\n", r.label)
			continue
		}
		if r.volume != "" {
			for _, s := range ss {
				got = append(got, listedBackup{r.volume, s})
			}
		}
		if *volume == "" {
			fmt.Fprintf(Out, "%s: %s, the newest %s taken %s, %s\n", r.label, plural(len(ss), "backup"), ss[0].ID, ss[0].Time.UTC().Format(time.RFC3339), ageOf(now.Sub(ss[0].Time)))
			continue
		}
		fmt.Fprintf(Out, "%s: %s at the target, newest first\n", r.label, plural(len(ss), "backup"))
		for _, s := range ss {
			in := ""
			if set := snapTag(s.Tags, "set"); set != "" {
				in = "  in set " + set
			}
			fmt.Fprintf(Out, "  %s  %s  %s%s%s\n", s.ID, s.Time.UTC().Format(time.RFC3339), ageOf(now.Sub(s.Time)), in, recordMark(known[r.volume], s))
		}
	}
	if *volume == "" && len(got) > 0 {
		printBySet(t, got, known, *all)
	}
	if failed > 0 {
		return ExitError
	}
	return ExitOK
}

// printBySet prints a tenant's backups by backup set, newest first: one line for each set, by
// its tag at the target, with its time and each volume's identifier; one line for each backup
// taken alone. Members of one set whose times differ are said not to be one instant.
func printBySet(t string, got []listedBackup, known map[string][]rbackup, all bool) {
	type group struct {
		set     string
		members []listedBackup
	}
	var groups []*group
	byset := map[string]*group{}
	for _, b := range got {
		set := snapTag(b.snap.Tags, "set")
		if g := byset[set]; set != "" && g != nil {
			g.members = append(g.members, b)
			continue
		}
		g := &group{set: set, members: []listedBackup{b}}
		groups = append(groups, g)
		if set != "" {
			byset[set] = g
		}
	}
	newest := func(g *group) time.Time {
		var n time.Time
		for _, m := range g.members {
			if m.snap.Time.After(n) {
				n = m.snap.Time
			}
		}
		return n
	}
	sort.SliceStable(groups, func(i, j int) bool { return newest(groups[i]).After(newest(groups[j])) })
	fmt.Fprintf(Out, "backups of %s by backup set, newest first (the backups of one set were taken at one instant on one node; a mark says this store did not record a backup, and volume restore cannot choose it):\n", t)
	for i, g := range groups {
		if !all && i == listGroupsShown {
			fmt.Fprintf(Out, "  and %d older lines: --all prints every one, and --volume NAME every backup of one volume\n", len(groups)-i)
			break
		}
		sort.SliceStable(g.members, func(a, b int) bool { return g.members[a].volume < g.members[b].volume })
		var each []string
		first, last := g.members[0].snap.Time, g.members[0].snap.Time
		for _, m := range g.members {
			each = append(each, m.volume+" "+m.snap.ID+recordMark(known[m.volume], m.snap))
			if m.snap.Time.Before(first) {
				first = m.snap.Time
			}
			if m.snap.Time.After(last) {
				last = m.snap.Time
			}
		}
		when := "taken " + first.UTC().Format(time.RFC3339Nano)
		if !first.Equal(last) {
			when = fmt.Sprintf("taken %s to %s, NOT one instant", first.UTC().Format(time.RFC3339Nano), last.UTC().Format(time.RFC3339Nano))
		}
		if g.set == "" {
			fmt.Fprintf(Out, "  alone, %s: %s\n", when, strings.Join(each, ", "))
		} else {
			fmt.Fprintf(Out, "  set %s, %s: %s\n", g.set, when, strings.Join(each, ", "))
		}
	}
}

// recordMark is "" for a backup this store recorded in the set its tag names, else a mark: not
// recorded, so volume restore cannot choose it; or recorded in another set, or alone. The
// store's record is what a restore chooses by.
func recordMark(known []rbackup, s restic.Snapshot) string {
	k, ok := findBackup(known, s.ID)
	if !ok {
		return " (not recorded by this store: volume restore cannot choose it)"
	}
	if set := snapTag(s.Tags, "set"); k.set != set && k.own {
		if k.set == "" {
			return " (this store records it as taken alone)"
		}
		return " (this store records it in set " + k.set + ")"
	}
	return ""
}

// snapTag is the value of a tag NAME=VALUE among a backup's tags, or "".
func snapTag(tags []string, name string) string {
	for _, t := range tags {
		if v, ok := strings.CutPrefix(t, name+"="); ok {
			return v
		}
	}
	return ""
}

func ageOf(d time.Duration) string {
	if d < 0 {
		return "in the future by " + (-d).Round(time.Second).String() + " (the clocks differ)"
	}
	return d.Round(time.Second).String() + " old"
}
