// Command tb is the tracer-bullet prototype: server, fake node, agent and CLI in one binary.
package main

import (
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"time"

	"tracerbullet/internal/api"
	"tracerbullet/internal/cli"
	"tracerbullet/internal/controllers"
	"tracerbullet/internal/fakenode"
	"tracerbullet/internal/model"
	"tracerbullet/internal/store"
)

func server(args []string) error {
	fs := flag.NewFlagSet("server", flag.ExitOnError)
	dir := fs.String("dir", "run", "state directory")
	listen := fs.String("listen", "127.0.0.1:7480", "listen address")
	noRestart := fs.Bool("no-restart", false, "never restart an instance whose process ended (round 3)")
	backoff := fs.Duration("backoff", 5*time.Second, "first restart backoff; doubles per failure in a row, capped at 5 min")
	fs.Parse(args)
	s, err := store.Open(*dir, model.Seed)
	if err != nil {
		return err
	}
	st := controllers.NewState(s)
	st.NoRestart, st.BackoffBase = *noRestart, *backoff
	go st.RunScheduler()
	go st.RunOutcomes()
	a := &api.Server{S: s, St: st}
	log.Printf("server: listening on %s, state in %s", *listen, *dir)
	return http.ListenAndServe(*listen, a.Handler())
}

func main() {
	log.SetFlags(log.Ltime | log.Lmicroseconds)
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: tb server|fakenode|agent|plan|apply|view|explain|delete|query|rollback ...")
		os.Exit(2)
	}
	args := os.Args[2:]
	var err error
	switch os.Args[1] {
	case "server":
		err = server(args)
	case "fakenode":
		err = fakenode.Main(args)
	case "agent":
		err = runAgent(args)
	case "plan":
		err = cli.Plan(args)
	case "apply":
		err = cli.Apply(args)
	case "delete":
		err = cli.Delete(args)
	case "view":
		err = cli.View(args)
	case "explain":
		err = cli.Explain(args)
	case "query":
		err = cli.Query(args)
	case "rollback":
		err = cli.Rollback(args)
	default:
		err = fmt.Errorf("unknown mode %q", os.Args[1])
	}
	if errors.Is(err, cli.ErrFailed) {
		os.Exit(3)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "tb:", err)
		os.Exit(1)
	}
}
