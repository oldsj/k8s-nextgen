package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"

	"go.etcd.io/raft/v3"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

const debugReleasePlanUsage = "debug release-plan --dir D   (0 carried or nothing to write, 2 refused)"

// debugReleasePlan prints what this release would do to the store in D at a server's start,
// without doing it: the plan the server prints before it writes its one finalize entry, or the
// refusal with its codes and lines (admission.ReadPlan, as the server's Finalize reads it). It
// writes no store entry and no finalize entry, needs no secret key, starts no controller and
// opens no port. It refuses a directory a server is using, by the store's own lock.
//
// Opening the store is a server's open, so it changes files in D though no store entry is
// written: the member takes the clean-stop marker and writes a new one at close, Raft writes a
// new term and appends its election entry (an empty entry with no payload) to the log, the
// database applies that entry, so its applied index and its stamp (this release) move, and a
// database that does not show a clean stop is rebuilt from the log. The store package has no
// open that writes nothing. Give it a copy of the directory.
func debugReleasePlan(args []string) int {
	fs := flag.NewFlagSet("debug release-plan", flag.ContinueOnError)
	dir := fs.String("dir", "", "a copy of the store's directory, which no server is using")
	if err := fs.Parse(args); err != nil || *dir == "" || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugReleasePlanUsage)
		return exitError
	}
	fail := func(format string, a ...any) int {
		fmt.Fprintf(os.Stderr, "nextgen debug release-plan: "+format+"\n", a...)
		return exitError
	}
	inUse := func() int {
		return fail("a server is using %s (it holds %s): copy the directory first, with the server stopped, and give the copy",
			*dir, filepath.Join(*dir, "LOCK"))
	}
	// Opening a directory that holds no store would make one: refuse before anything is opened.
	segs, _ := filepath.Glob(filepath.Join(*dir, "raft", "*.seg"))
	if len(segs) == 0 {
		return fail("%s holds no store (no raft/*.seg)", *dir)
	}
	if restore.InUse(*dir) {
		return inUse()
	}
	// Raft's lines about the open's election are not the reader's concern.
	raft.SetLogger(&raft.DefaultLogger{Logger: log.New(io.Discard, "", 0)})
	s, err := store.Open(*dir, store.Options{})
	if err != nil {
		switch {
		case strings.Contains(err.Error(), "in use by another process"):
			return inUse()
		case strings.Contains(err.Error(), kinds.CodeStoreNewer):
			// Refused before the member opens (store.Open reads state.db read-only): the server
			// refuses it with these words, and D is unchanged.
			fmt.Println(err)
			fmt.Printf("%s was refused before its store was opened: no store entry was written\n", *dir)
			return exitRejected
		}
		return fail("the store does not open: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	code := releasePlan(ctx, s, *dir)
	if err := s.Close(); err != nil {
		fmt.Fprintf(os.Stderr, "nextgen debug release-plan: closing the store: %v\n", err)
		if code == exitOK {
			code = exitError
		}
	}
	if code != exitError {
		fmt.Printf("no store entry was written to %s; opening it took and wrote again its clean-stop marker and added Raft's election entry, with no payload, at a new term, which state.db applied under release %d's stamp\n",
			*dir, release.Version)
	}
	return code
}

// releasePlan prints the plan as the server's Finalize prints it, with the first line saying
// that nothing is written.
func releasePlan(ctx context.Context, s store.Store, dir string) int {
	if err := admission.WaitApplied(ctx, s, time.Minute); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug release-plan:", err)
		return exitError
	}
	if s.Status().Generation == 0 {
		fmt.Fprintf(os.Stderr, "nextgen debug release-plan: %s holds no seed: a server would write release %d's seed there\n", dir, release.Version)
		return exitError
	}
	p, err := admission.ReadPlan(ctx, s, store.ScanBudget)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nextgen debug release-plan: reading the store for this release's plan: %v\n", err)
		return exitError
	}
	switch {
	case p.Refusal != nil:
		if lines := p.Lines(); len(lines) > 0 && p.From <= p.To {
			fmt.Printf("release %d refuses this store at cluster version %d, and writes no store entry. The plan:\n", p.To, p.From)
			for _, l := range lines {
				fmt.Println(l)
			}
		}
		fmt.Println(p.Refusal)
		return exitRejected
	case !p.Changes():
		fmt.Printf("release %d opens this store as it is: nothing to write\n", p.To)
		return exitOK
	}
	fmt.Printf("release %d would bring this store forward from cluster version %d, in one finalize entry that adds %d schema objects; nothing is written here. The plan:\n",
		p.To, p.From, p.SchemaObjects())
	for _, l := range p.Lines() {
		fmt.Println(l)
	}
	return exitOK
}
