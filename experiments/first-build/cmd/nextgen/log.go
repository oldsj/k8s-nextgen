package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"

	"go.etcd.io/raft/v3/raftpb"

	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
)

const logUsage = "log verify --dir D | log read --dir D --from I [--to J]"

// runLog reads a member's kept log, sealed and live segments, from its files only. It
// never writes, so it can run beside a server or on a copy.
func runLog(args []string) int {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: nextgen", logUsage)
		return exitError
	}
	fs := flag.NewFlagSet("log "+args[0], flag.ContinueOnError)
	dir := fs.String("dir", "", "the member's directory")
	from := fs.Uint64("from", 1, "the first index to read")
	to := fs.Uint64("to", 0, "the last index to read (default the last)")
	if err := fs.Parse(args[1:]); err != nil || *dir == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen", logUsage)
		return exitError
	}
	switch args[0] {
	case "verify":
		r, err := raftlog.Verify(*dir)
		if err != nil {
			return logFail(err)
		}
		from := "from the first record kept"
		switch {
		case r.Anchored && r.First == 1:
			from = "from chain(0)"
		case r.Anchored:
			from = fmt.Sprintf("from the chain retention recorded before index %d", r.First)
		}
		fmt.Printf("log ok: indexes %d..%d in %d segments, %d bytes; chain checked %s; chain(%d) %s\n",
			r.First, r.Last, r.Segments, r.Bytes, from, r.Last, r.Chain)
		if r.TornTail != "" {
			fmt.Printf("torn tail: %s (the server cuts it at its next start)\n", r.TornTail)
		}
		return exitOK
	case "read":
		ents, err := raftlog.Read(*dir, *from, *to)
		if err != nil {
			return logFail(err)
		}
		for _, e := range ents {
			line := map[string]any{"index": e.GetIndex(), "term": e.GetTerm(), "type": e.GetType().String()}
			// A normal entry's data is the member's envelope (version 1, then a 16-byte
			// proposal ID) around the payload; see internal/store/member.
			switch d := e.GetData(); {
			case e.GetType() == raftpb.EntryNormal && len(d) > 17 && d[0] == 1 && json.Valid(d[17:]):
				line["proposal"] = hex.EncodeToString(d[1:17])
				line["entry"] = json.RawMessage(d[17:])
				line["bytes"] = len(d) - 17 // the payload as stored: what usage charges, less its fixed 1 KiB
			case len(d) > 0:
				line["data"] = d
			}
			b, _ := json.Marshal(line)
			fmt.Println(string(b))
		}
		return exitOK
	}
	fmt.Fprintln(os.Stderr, "usage: nextgen", logUsage)
	return exitError
}

func logFail(err error) int {
	var bad *raftlog.BadRecord
	var fe *raftlog.FormatError
	switch {
	case errors.As(err, &fe):
		fmt.Fprintln(os.Stderr, "nextgen:", fe.Msg)
	case errors.As(err, &bad):
		fmt.Fprintln(os.Stderr, "log bad:", bad)
	default:
		fmt.Fprintln(os.Stderr, "nextgen log:", err)
	}
	return exitError
}
