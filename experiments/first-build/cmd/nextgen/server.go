package main

import (
	"cmp"
	"context"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/controllers"
	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/decider"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

const serverUsage = "server --dir D [--listen A] [--tokens F] [--secret-key F] [--schema-budget N] [--fair-waiting N] [--commit-deadline D] [--snapshot-every N] [--log-segment-bytes B] [--log-keep-age D] [--log-keep-bytes B] [--db-check rebuild|full|quick|off] [--accept-log-loss] [--checkpoint-every D] [--checkpoint-step B] [--checkpoint-restart B] [--checkpoint-cap B] [--checkpoint-sync=true] [--time-scale N] [--progress-deadline D]"

func runServer(args []string) int {
	if err := server(args); err != nil {
		if fe := (*raftlog.FormatError)(nil); errors.As(err, &fe) {
			fmt.Fprintln(os.Stderr, "nextgen:", fe.Msg) // the one line "Refusing an old store" gives
			return exitError
		}
		if errors.Is(err, authz.ErrOldFormat) {
			fmt.Fprintln(os.Stderr, "nextgen:", strings.TrimSuffix(err.Error(), ": "+authz.ErrOldFormat.Error()))
			return exitError
		}
		fmt.Fprintln(os.Stderr, "nextgen server:", err)
		return exitError
	}
	return exitOK
}

func server(args []string) error {
	fs := flag.NewFlagSet("server", flag.ContinueOnError)
	dir := fs.String("dir", "", "the member's directory")
	listen := fs.String("listen", "127.0.0.1:0", "the API's address, plain HTTP: a loopback IP and port only")
	tlsOpt := tlsFlags(fs) // --listen-tls (server_tls.go)
	tokens := fs.String("tokens", "", "the token file (default DIR/tokens)")
	secretKey := fs.String("secret-key", "", "the secret provider's root key, a file readable by its owner only (default "+secrets.RootKeyDir+"/secrets-HASH.key as root, else ~/.config/nextgen/secrets-HASH.key, HASH named for DIR; never in DIR, never in a backup of DIR); made on the first start")
	dnsAuthority := fs.String("dns-authority", "", "test hook: ask only this host:port as every domain's authoritative DNS server")
	schemaBudget := fs.Int("schema-budget", 10_000, "schema objects the store may hold")
	tenantBudget := fs.Int("tenant-budget", 20_000, "live tenants the store may hold, the root included")
	fairWaiting := fs.Int("fair-waiting", 4, "turns one actor may have waiting")
	commitDeadline := fs.Duration("commit-deadline", 30*time.Second, "how long admission waits for a proposal to apply; past it the entry's fate is unknown and the server exits")
	every := fs.Uint64("snapshot-every", 0, "entries between log snapshots (default 10,000)")
	logDef := raftlog.DefaultRetention()
	logSeg := fs.Int64("log-segment-bytes", logDef.SegmentBytes, "a live log segment this large is closed; at the next log snapshot the segments below it are sealed into raft/history")
	logAge := fs.Duration("log-keep-age", logDef.KeepAge, "sealed log segments older than this are removed; 0 keeps any age")
	logBytes := fs.Int64("log-keep-bytes", logDef.KeepBytes, "sealed log segments past this many bytes are removed, oldest first; 0 keeps any size")
	acceptLoss := fs.Bool("accept-log-loss", false, "start even if the log ends below what state.db, the clean-stop marker or the log's hard state show it reached; the missing entries are dropped, and the server says which")
	dbCheck := fs.String("db-check", "rebuild", "how the database is checked at start: rebuild (trust it only after a clean stop whose SHA-256 it still has; otherwise rebuild it from the log snapshot and the log without reading it), or full (integrity_check), quick (quick_check) or off, which rebuild only on damage they find and serve pages that reverted to an older copy")
	def := store.DefaultCheckpoints()
	ckEvery := fs.Duration("checkpoint-every", def.Every, "a background step runs at least this often while the log has uncopied frames; 0 turns the floor off")
	ckStep := fs.Int64("checkpoint-step", def.StepBytes, "uncopied log bytes that start a background step; 0 leaves only --checkpoint-every")
	ckRestart := fs.Int64("checkpoint-restart", def.RestartBytes, "log bytes past which the apply loop copies the rest, so the log restarts; 0 turns it off")
	ckCap := fs.Int64("checkpoint-cap", def.CapBytes, "log or uncopied bytes past which the apply loop waits and copies; 0 turns it off")
	ckSync := fs.Bool("checkpoint-sync", def.SyncDB, "sync the database file after each background step")
	scale := fs.Int("time-scale", 1, "divide the stage 2 timings by N (the script runs at 10)")
	progress := fs.Duration("progress-deadline", 0, "an outcome not converged by then fails (default 10 min, scaled)")
	if _, err := cli.Parse(fs, args); err != nil {
		return err
	}
	if *dir == "" {
		return errors.New("--dir is required")
	}
	if err := plainListen(*listen); err != nil { // before anything is opened (listen.go)
		return err
	}
	if err := tlsOpt.check(); err != nil {
		return err
	}
	if *tokens == "" {
		*tokens = filepath.Join(*dir, "tokens")
	}
	// A restore of this store and a server of it exclude each other: the server holds
	// DIR.lock shared for as long as it runs, and `nextgen restore` takes it exclusively
	// from its first check to its last line.
	restoreLock, err := restore.Lock(*dir, false)
	if err != nil {
		return err
	}
	defer restoreLock.Close()
	known := append(append(append([]string{}, store.CrashPoints...), admission.CrashPoints...), api.CrashPoints...)
	if err := crashpoint.Check(known); err != nil {
		return err
	}
	toks, err := authz.LoadTokens(*tokens)
	if err != nil {
		return err
	}
	// Every token line refused because its node was given as lost at a restore is said once,
	// with the reason: at start, and when a reload brings a new one.
	var saidMu sync.Mutex
	said := map[[32]byte]bool{}
	sayRefused := func() {
		saidMu.Lock()
		defer saidMu.Unlock()
		for _, l := range toks.Refused() {
			if !said[l.Hash] {
				said[l.Hash] = true
				fmt.Printf("tokens: the line for node %s added %s is refused: %s. Or in one step, which removes the node's refused lines first: nextgen token add --file %s --node %s --dir %s\n",
					l.Name, cmp.Or(l.Added, "at a time the file does not record"), toks.WhyRefused(l.Hash), *tokens, l.Name, *dir)
			}
		}
	}
	if err := os.MkdirAll(*dir, 0o700); err != nil {
		return err
	}
	// The secret provider opens before the store, so a missing or wrong root key refuses the
	// start with one line and nothing changed.
	if *secretKey == "" {
		if *secretKey, err = secrets.DefaultKeyPath(*dir); err != nil {
			return err
		}
	}
	sp, err := secrets.Open(*dir, *secretKey)
	if err != nil {
		return err
	}
	addrFile := filepath.Join(*dir, "nextgen.addr")
	os.Remove(addrFile)

	cp := def
	cp.Every, cp.StepBytes, cp.RestartBytes, cp.CapBytes, cp.SyncDB = *ckEvery, *ckStep, *ckRestart, *ckCap, *ckSync
	o := store.Options{}
	o.Member.Checkpoints = cp
	o.Member.SnapshotEvery = *every
	o.Member.DBCheck = *dbCheck
	o.Member.AcceptLogLoss = *acceptLoss
	o.Member.Log = raftlog.Retention{SegmentBytes: *logSeg, KeepAge: *logAge, KeepBytes: *logBytes}
	// The running clock runs from before the store opens: entries take their running time
	// from it, and it continues from the last entry once the log is applied.
	t := timing.Real().Scaled(*scale)
	if *progress > 0 {
		t.ProgressDeadline = *progress
	}
	clock := runclock.StartWith(t.PauseTick, t.PauseThreshold)
	defer clock.Stop()
	o.Clock = clock
	// The stop signals are caught before the store opens, which takes its clean-stop marker:
	// a stop from then on, however soon after the start, closes the store and writes it again.
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	s, err := store.Open(*dir, o)
	if err != nil {
		return err
	}
	// A close that cannot write the marker is said, so a stop that leaves none is not silent;
	// the next start then rebuilds the database from the log snapshot and the log.
	defer func() {
		if err := s.Close(); err != nil {
			fmt.Fprintf(os.Stderr, "nextgen server: the store did not stop cleanly, so its next start rebuilds the database: %v\n", err)
		}
	}()
	st := s.Status()
	fig := figures(st)
	fmt.Printf("member %v leads at term %v; voters %v; log %v..%v; applied %v\n",
		fig["member"], fig["term"], fig["voters"], fig["first"], fig["last"], fig["applied"])
	fmt.Printf("pragmas: %v\n", fig["pragmas"])
	if d, ok := fig["db_damage"]; ok {
		fmt.Printf("database check (%v) found damage, so the database was rebuilt: %v\n", fig["db_check"], d)
	} else {
		fmt.Printf("database check (%v): ok in %v ms\n", fig["db_check"], fig["db_check_ms"])
	}
	fmt.Printf("last stop: %v\n", fig["last_stop"])
	// A store put in place by `nextgen restore` carries a marker. Nothing decided at or
	// before the backup's last revision was decided by this control plane.
	mark, err := restore.ReadMarker(*dir)
	if err != nil {
		return err
	}
	var restoredAt time.Time
	var restoredIdx rev.Index
	var nodesLost []string
	if mark != nil {
		if restoredIdx, err = rev.ParseIndex(mark.Index); err != nil {
			return fmt.Errorf("%s: its index %q does not read: %v", filepath.Join(*dir, restore.MarkerName), mark.Index, err)
		}
		restoredAt, nodesLost = mark.At, mark.NodesLost
		// A node given as lost stays out whatever token file this server reads.
		toks.RefuseNodes(mark.NodesLost, mark.At)
		sayRefused()
		at, _ := filepath.Abs(*tokens)
		mine, err1 := os.Stat(at)
		theirs, err2 := os.Stat(mark.Tokens)
		if mark.Tokens != "" && (err1 != nil || err2 != nil || !os.SameFile(mine, theirs)) {
			fmt.Printf("restored: the restore wrote the backup's token file to %s; this server reads %s. The tokens in force are this file's, not the backup's\n", mark.Tokens, at)
		}
		fmt.Printf("restored: put in place %s from backup %s (made %s), whose last revision is index %s; nothing a node reported before that is known now\n",
			mark.At.UTC().Format(time.RFC3339), mark.Backup, mark.Made, mark.Index)
		if !strings.HasPrefix(fmt.Sprint(fig["last_stop"]), "clean") {
			fmt.Println("if this is the first start since the restore, the last stop reads as not clean because a backup is a copy of a running store: expected")
		}
	}
	// The hold: a restored control plane writes nothing outside the machine until a person
	// says it is the live one. Set before any controller starts.
	restore.SetHold(*dir, mark)
	if held, why := restore.Held(); held {
		fmt.Printf("HELD: %s\n", why)
	} else if mark != nil && mark.LiftedAt != nil {
		fmt.Printf("restored: %s said this control plane is the live one at %s\n", mark.LiftedBy, mark.LiftedAt.UTC().Format(time.RFC3339))
	}
	if at, err := filepath.Abs(*tokens); err == nil {
		if err := restore.RecordTokens(*dir, at); err != nil {
			return err
		}
	}
	if r := fig["rebuilt_from"]; r != uint64(0) {
		fmt.Printf("rebuilt from snapshot %v, and entries %v..%v\n", r, r.(uint64)+1, fig["last"])
	}

	q := fairq.New(fairq.Options{MaxWaiting: *fairWaiting})
	adm := admission.New(s, q, admission.Options{SchemaBudget: *schemaBudget, TenantBudget: *tenantBudget, Budget: store.ScanBudget, CommitDeadline: *commitDeadline})
	seeded, err := adm.Run(ctx)
	if err != nil {
		return err
	}
	// A store made by an older release is brought forward to this one with one finalize entry,
	// or refused with a plan that names each refused change; a store a newer release brought
	// forward is refused (plans/stage3.md, slice 1). Before anything is admitted.
	if !seeded.Written {
		if _, err := adm.Finalize(ctx, os.Stdout); err != nil {
			return err
		}
	}
	// The cluster's running time continues from the last applied entry's.
	if v0, err := s.Read(ctx, store.ScanBudget); err == nil {
		if _, run, err := v0.Times(); err == nil {
			clock.SetBase(runclock.Running(time.Duration(run) * time.Millisecond))
		}
		v0.Close()
	}
	fmt.Printf("running time continues from %.1f s\n", clock.Cluster().Seconds())
	// Enrolment: the actors and grants match the token file before anything is admitted.
	enrolled, err := adm.Enrol(ctx, toks.Lines())
	for _, l := range enrolled {
		fmt.Println(l)
	}
	if err != nil {
		return err
	}
	st = s.Status()
	if seeded.Written {
		fmt.Printf("seed written at index %s: generation %d, %d schema objects\n", seeded.Index, st.Generation, st.Engine.SchemaObjects)
	} else {
		fmt.Printf("seed found at index %s: generation %d, %d schema objects\n", seeded.Index, st.Generation, st.Engine.SchemaObjects)
	}

	// Stage 2: the running clock, evidence, sessions and controllers.
	logf := func(format string, args ...any) {
		fmt.Printf("%s %s\n", time.Now().Format("15:04:05.000"), fmt.Sprintf(format, args...))
	}
	ev := evidence.New(t, clock)
	var ctrls *controllers.Controllers
	secSvc := &secrets.Service{Store: s, Admit: adm, Provider: sp, Budget: store.ScanBudget}
	// The sealed file's map of tenant identity to path is filled at start, so a file an older
	// build wrote gains it before any fresh store needs it (plans/recoverable.md, A2).
	if err := secSvc.KeepTenants(ctx); err != nil {
		return fmt.Errorf("secrets: keeping the map of tenants in %s: %v", secrets.FileName, err)
	}
	if found, made, nv, nt := sp.Adopting(); found {
		if made {
			fmt.Printf("secrets: a new %s was made under the kept root key, the key %s is sealed under\n", secrets.FileName, secrets.AdoptName)
		}
		fmt.Printf("secrets: %s, an earlier store's sealed file, opens under the root key: %d values in %d tenants by path; nextgen secret adopt --tenant T --plan lists a tenant's, with no value\n", secrets.AdoptName, nv, nt)
	}
	reg := session.New(session.Options{Timing: t, Clock: clock, Store: s, Admit: adm, Evidence: ev, Budget: store.ScanBudget, Logf: logf, Keys: secSvc,
		Restored: restoredAt, RestoredIndex: restoredIdx, NodesLost: nodesLost,
		BackupKey: backupKeyHook(*secretKey), // backup_keyhook.go
		OnPlaceable: func() {
			if ctrls != nil {
				ctrls.SessionsChanged()
			}
		},
		OnFramed: func(insts []ident.ID) {
			if ctrls != nil {
				ctrls.FramedChanged(insts)
			}
		}})
	if err := reg.Start(ctx); err != nil {
		return err
	}
	buckets := diag.NewBuckets(t.Bucket, t.Refill)
	started := time.Now()
	var startIdx rev.Index
	if v0, err := s.Read(ctx, store.ScanBudget); err == nil {
		startIdx = v0.Index()
		v0.Close()
	}
	// Sign-in at the gateway: the controller that reads the identity provider and keeps the
	// sign-in key. A test may shorten its refresh and its first retry, with the test hooks on.
	signIn := controllers.SignInOptions{Secrets: secSvc}
	if d, err := time.ParseDuration(os.Getenv("NEXTGEN_SIGNIN_REFRESH")); err == nil && d > 0 && os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		signIn.Refresh, signIn.Backoff = d, d
	}
	signIn.AllowLoopback = os.Getenv("NEXTGEN_TEST_HOOKS") == "1" && os.Getenv("NEXTGEN_SIGNIN_ALLOW_LOOPBACK") == "1"
	// The secrets controller asks the provider about each secret every 10 min. A test may
	// shorten the period, with the test hooks on.
	var secretsPeriod time.Duration
	if d, err := time.ParseDuration(os.Getenv("NEXTGEN_SECRETS_PERIOD")); err == nil && d > 0 && os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		secretsPeriod = d
	}
	// A test may name a file of versions whose values a check removes from the provider.
	if os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		secSvc.TestRemove = os.Getenv("NEXTGEN_TEST_SECRET_REMOVE")
	}
	// controller:backups (plans/lose-the-machine.md, L1). A test may shorten every volume's
	// period and the store's backup timer's hour, with the test hooks on. The store's own
	// backup.last, beside the store, is read every second: one small file.
	var backups controllers.BackupOptions
	if os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		if d, err := time.ParseDuration(os.Getenv("NEXTGEN_BACKUP_PERIOD")); err == nil && d > 0 {
			backups.Period = d
		}
		if d, err := time.ParseDuration(os.Getenv("NEXTGEN_STORE_BACKUP_PERIOD")); err == nil && d > 0 {
			backups.StoreHour = d
		}
	}
	ctrls = controllers.New(controllers.Options{Timing: t, Store: s, Admit: adm, Evidence: ev, Sessions: reg, Budget: store.ScanBudget,
		Buckets: buckets, Clock: clock, Logf: logf,
		Certs: controllers.CertOptions{Secrets: secSvc, DNSAuthority: *dnsAuthority}, Secrets: secSvc, SecretsPeriod: secretsPeriod, SignIn: signIn,
		Backups: backups})
	ev.OnChange = ctrls.EvidenceChanged
	if err := ctrls.Start(ctx); err != nil {
		return err
	}
	ev.WatchStoreBackup(ctx, filepath.Join(*dir, evidence.BackupLastName), time.Second)
	// The decision counters, logged when they change, at most once a minute: the run's record of
	// how often controllers met Q0101 and the longest a decision waited.
	go func() {
		last := ""
		for done := false; !done; {
			select {
			case <-ctx.Done():
				done, last = true, ""
			case <-time.After(time.Minute):
			}
			line := fmt.Sprintf("decisions: Q0101 refusals %d, resends after an unknown result %d, longest wait %d ms",
				decider.Refusals.Load(), decider.Unknown.Load(), time.Duration(decider.LongestWait.Load()).Milliseconds())
			if line != last {
				logf("%s", line)
				last = line
			}
		}
	}()
	stage2 := func() []store.Figure {
		count, total := clock.Paused()
		var last int64
		if ps := clock.Pauses(); len(ps) > 0 {
			last = ps[len(ps)-1].Length.Milliseconds()
		}
		figs := []store.Figure{{Name: "sessions_open", Value: reg.Open()}, {Name: "pauses", Value: count},
			{Name: "last_pause_ms", Value: last}, {Name: "running_lag_ms", Value: total.Milliseconds()},
			{Name: "decision_refusals", Value: decider.Refusals.Load()}, {Name: "decision_resends", Value: decider.Unknown.Load()},
			{Name: "decision_longest_wait_ms", Value: time.Duration(decider.LongestWait.Load()).Milliseconds()}}
		for _, f := range t.Fields() {
			figs = append(figs, store.Figure{Name: f.Name, Value: f.Value})
		}
		figs = append(figs, ctrls.Figures()...)
		figs = append(figs, reg.Figures()...) // output reads (plans/home-cluster.md, 1.1)
		if mark != nil {
			figs = append(figs, store.Figure{Name: "restored_at", Value: mark.At.UTC().Format(time.RFC3339)},
				store.Figure{Name: "restored_from", Value: mark.Backup}, store.Figure{Name: "restored_index", Value: mark.Index})
			if held, why := restore.Held(); held {
				figs = append(figs, store.Figure{Name: "held", Value: why})
			} else if now := restore.HoldState(); now != nil && now.LiftedAt != nil {
				figs = append(figs, store.Figure{Name: "live_said_by", Value: now.LiftedBy}, store.Figure{Name: "live_said_at", Value: now.LiftedAt.UTC().Format(time.RFC3339)})
			}
		}
		return figs
	}

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	// The API reads with its own four readers; the controllers, sessions and the secrets
	// service keep the server's four (store/readers.go). Admission's reads for an API request
	// are the API's too: every request's context is marked, below.
	apiStore := store.ForAPI(s)
	srv := &http.Server{Handler: apiReads((&api.Server{TestHooks: os.Getenv("NEXTGEN_TEST_HOOKS") == "1", Known: known, Store: apiStore, Admit: adm, Tokens: toks, Authz: authz.Grants{Store: grantReader{apiStore}}, Budget: store.DefaultBudget,
		Nodes: reg, Evidence: ev, Buckets: buckets, Started: started, StartIdx: startIdx, Restored: restoredAt, RestoredIdx: restoredIdx, Timing: t, Running: clock.Cluster, Figures: stage2,
		Secrets: secSvc, Controllers: ctrls,
		Enrol: func(ctx context.Context) ([]string, error) {
			// Enrolment on demand: the token file again, then the actors and grants to match.
			if err := toks.Reload(); err != nil {
				return nil, err
			}
			sayRefused()
			lines, err := adm.Enrol(ctx, toks.Lines())
			for _, l := range lines {
				logf("%s", l)
			}
			return lines, err
		}}).Handler())}
	errc := make(chan error, 1)
	go func() { errc <- srv.Serve(ln) }()
	stopTLS, err := tlsOpt.start(ctx, *dir, sp, s, srv.Handler) // the authority, and --listen-tls (server_tls.go)
	if err != nil {
		return err
	}
	defer stopTLS()
	tmp := addrFile + ".tmp"
	if err := os.WriteFile(tmp, []byte(ln.Addr().String()+"\n"), 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, addrFile); err != nil {
		return err
	}
	fmt.Printf("listening on %s\n", ln.Addr())

	select {
	case <-ctx.Done():
	case err := <-errc:
		return err
	}
	sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	stopTLS()
	srv.Shutdown(sctx)
	os.Remove(addrFile)
	fmt.Println("stopped")
	return nil
}

func figures(st store.Status) map[string]any {
	m := map[string]any{}
	for _, f := range st.Figures {
		m[f.Name] = f.Value
	}
	return m
}

// apiReads marks every request's context, so the reads made for it, admission's included,
// draw on the API's readers (store.ForAPIRequest).
func apiReads(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h.ServeHTTP(w, r.WithContext(store.ForAPIRequest(r.Context())))
	})
}

// grantReader reads an actor's live grants for authz.Grants, from a fresh view, as admission
// reads them in a write's turn (admission.GrantsOf).
type grantReader struct{ s store.Store }

func (g grantReader) GrantsOf(ctx context.Context, actor ident.ID) ([]authz.Grant, error) {
	v, err := g.s.Read(ctx, store.DefaultBudget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	return admission.GrantsOf(v, actor)
}
