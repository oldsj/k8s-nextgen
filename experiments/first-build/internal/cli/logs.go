package cli

import (
	"bytes"
	"flag"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// LogsUsage is the logs command's usage line.
const LogsUsage = "logs workload NAME --tenant T [--generation G] [--tail N] [--follow] [--bytes B]"

// Logs prints a workload's output, read from its node through the API (plans/home-cluster.md,
// 1.1). The output goes to stdout as the node holds it; what it is (the node, the generation,
// how many bytes the node holds) and why a follow ended go to stderr, so stdout is the output
// alone.
func Logs(args []string) int {
	fs := flag.NewFlagSet("logs", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	gen := fs.Int64("generation", 0, "the generation to read: the instance's current one by default; the node keeps the last ended ones")
	tail := fs.Int("tail", -1, "print the last N lines of what was read")
	follow := fs.Bool("follow", false, "print new output as it comes, until the generation ends or the workload is deleted")
	size := fs.Int64("bytes", nodeproto.OutputMax, fmt.Sprintf("read the last B bytes, at most %d", nodeproto.OutputMax))
	// --repeat N reads N times and prints only a count, to show that reads write nothing to
	// the store (scripts/logs.sh, 1.1.7).
	repeat := fs.Int("repeat", 1, "")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 2 || pos[0] != "workload" || *repeat < 1 || (*repeat > 1 && *follow) {
		return usageErr("logs", "usage: "+LogsUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	q := api.LogsQuery{Tenant: TenantPath(*tenant), Name: pos[1], Generation: *gen, Size: *size, Follow: *follow}

	if *repeat > 1 {
		var total int64
		for i := range *repeat {
			var read *api.LogsRead
			bad := ""
			err := c.Logs(cx, q, func(f api.LogsFrame) bool {
				switch {
				case f.Read != nil:
					read = f.Read
				case f.Error != "":
					bad = f.Error
				case f.Head != nil && f.Head.Away != "":
					bad = f.Head.Away
				}
				return true
			})
			if err != nil {
				return fail(fmt.Errorf("read %d: %w", i+1, err))
			}
			if read == nil {
				return fail(fmt.Errorf("read %d: %s", i+1, bad))
			}
			total += read.Bytes
		}
		fmt.Fprintf(Err, "%d reads, %d bytes in all\n", *repeat, total)
		return ExitOK
	}

	var head *api.LogsHead
	var buf bytes.Buffer // the first read, when --tail cuts it
	first := true        // until the first read's Read frame: later data is the follow's
	code := ExitOK
	err = c.Logs(cx, q, func(f api.LogsFrame) bool {
		switch {
		case f.Head != nil:
			head = f.Head
			printHead(head)
			if head.Away != "" {
				code = ExitError
			}
		case len(f.Data) > 0:
			if *tail >= 0 && first {
				buf.Write(f.Data)
			} else {
				Out.Write(f.Data)
			}
		case f.Read != nil && f.Read.Lost > 0:
			// Before the data of a read that fell behind: the gap is here.
			fmt.Fprintf(Err, "lost: %d bytes of output here, which the node no longer holds\n", f.Read.Lost)
		case f.Read != nil:
			if *tail >= 0 && first {
				Out.Write(lastLines(buf.Bytes(), *tail, f.Read.Held > f.Read.Bytes))
				buf.Reset()
			}
			first = false
			r := f.Read
			line := fmt.Sprintf("%d bytes of %d held by node %s for generation %d", r.Bytes, r.Held, head.Node, head.Generation)
			if r.Ended {
				line += ", which has ended"
			}
			fmt.Fprintln(Err, line)
		case f.End != "":
			fmt.Fprintln(Err, "end: "+f.End)
		case f.Error != "":
			fmt.Fprintln(Err, "error: "+f.Error)
			code = ExitError
		}
		return true
	})
	if err != nil {
		return fail(err)
	}
	return code
}

func printHead(h *api.LogsHead) {
	if h.Instance == "" {
		fmt.Fprintf(Err, "workload %s in %s has no instance\n", h.Workload, h.Tenant)
	} else {
		line := fmt.Sprintf("workload %s in %s: instance %s on node %s, generation %d", h.Workload, h.Tenant, h.Instance, h.Node, h.Generation)
		if h.Current != h.Generation {
			line += fmt.Sprintf(" (the instance is at generation %d now, %s)", h.Current, h.State)
		} else {
			line += ", " + h.State
		}
		fmt.Fprintln(Err, line)
	}
	if h.Hold != "" {
		fmt.Fprintf(Err, "the workload is held: %s; this is the output of its last generation\n", h.Hold)
	}
	if h.Away == "" {
		return
	}
	fmt.Fprintln(Err, h.Away)
	if h.Now != "" {
		fmt.Fprintln(Err, "now: "+h.Now)
	}
	if len(h.Diagnosis) == 0 {
		fmt.Fprintln(Err, "no diagnosis is open for the workload")
	}
	for i, l := range h.Diagnosis {
		if i == 0 {
			fmt.Fprintln(Err, "diagnosis: "+l)
		} else {
			fmt.Fprintln(Err, "  "+l)
		}
	}
	if len(h.Output) > 0 {
		fmt.Fprintln(Err, "the last lines the node reported:")
		for _, l := range h.Output {
			fmt.Fprintln(Err, "  "+l)
		}
	}
}

// lastLines is the last n lines of b. cut says b may start inside a line, which is then left
// out.
func lastLines(b []byte, n int, cut bool) []byte {
	if cut {
		if i := bytes.IndexByte(b, '\n'); i >= 0 {
			b = b[i+1:]
		} else {
			b = nil
		}
	}
	if n == 0 {
		return nil
	}
	end := len(b)
	if end > 0 && b[end-1] == '\n' {
		end--
	}
	i := end
	for range n {
		j := bytes.LastIndexByte(b[:i], '\n')
		if j < 0 {
			return b
		}
		i = j
	}
	return b[i+1:]
}
