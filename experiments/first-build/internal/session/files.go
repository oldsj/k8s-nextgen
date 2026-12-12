package session

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// Declared files in the assignment (plans/home-cluster.md, 1.2). An instance runs with every
// file its workload's revision declares, or does not start. Two cases send an instance
// without its files, and each sends in their place a secret delivery whose Error says why:
// every agent since protocol version 7 refuses to start an instance with such a delivery, and
// reports the error as its start error (R0109), so the instance does not run without them.

// filesWithheld is the name of the delivery sent in place of an instance's files. It names no
// secret of the store: plan refuses a file at or below the secrets' place, and the delivery
// holds no value.
const filesWithheld = "declared-files"

// withhold replaces a's files with the delivery that refuses its start, saying why.
func withhold(a *nodeproto.Assignment, why string) {
	n := len(a.Files)
	a.Files = []nodeproto.File{}
	a.Secrets = append(a.Secrets, nodeproto.SecretDelivery{Secret: filesWithheld, Deliver: "file",
		Path: nodeproto.SecretPlace + filesWithheld, Mode: 0o400, User: -1, Values: []nodeproto.SecretValue{},
		Error: fmt.Sprintf("the instance's %d declared files were not sent: %s", n, why)})
}

// filesForVersion leaves out every file for a session below nodeproto.FilesSince, whose agent
// would ignore them and start the instance without them.
func filesForVersion(set []nodeproto.Assignment, protocol int) {
	if protocol >= nodeproto.FilesSince {
		return
	}
	for i := range set {
		if len(set[i].Files) > 0 {
			withhold(&set[i], fmt.Sprintf("the node's agent speaks protocol version %d, below %d, and cannot deliver them; the instance starts once the agent is upgraded", protocol, nodeproto.FilesSince))
		}
	}
}

// Framed is an instance whose declared files the node's last assignment set withheld because,
// with them, the set would pass one frame: the node, what the set would encode to with every
// file, and what one set may encode to. The diagnoses controller opens R0115 on its workload
// while it is so (plans/home-cluster.md, 1.2, fix round).
type Framed struct {
	Node       string
	Generation int64
	Total, Cap int
}

// fitFrame withholds files, one instance at a time, until size() fits nodeproto.AssignBudget.
// A set over the frame would not be sent at all and the session would end, with every instance
// on the node; this way only the instances whose files do not fit stay unstarted, each saying
// why. The newcomer loses: an instance whose files this node's incarnation was already sent
// (held) keeps them while an instance that is new to it, or a new generation, gives them up;
// within each, the most file bytes first, and among equals the first in the set, which is in
// name order. It returns the positions in set of the instances withheld, and the size with
// every file.
func fitFrame(set []nodeproto.Assignment, size func() int, held func(nodeproto.Assignment) bool) ([]int, int) {
	var out []int
	total := size()
	for n := total; n > nodeproto.AssignBudget; n = size() {
		best, most, kept := -1, 0, true
		for i := range set {
			b := 0
			for _, f := range set[i].Files {
				b += len(f.Content)
			}
			if b == 0 {
				continue
			}
			h := held(set[i])
			if best < 0 || kept && !h || kept == h && b > most {
				best, most, kept = i, b, h
			}
		}
		if best < 0 {
			break
		}
		withhold(&set[best], fmt.Sprintf("the node's assignment set, with them, would pass the %d-byte frame the node protocol carries (R0115); place the workload on another node, or put the files in its image or on a volume", nodeproto.MaxFrame))
		out = append(out, best)
	}
	return out, total
}
