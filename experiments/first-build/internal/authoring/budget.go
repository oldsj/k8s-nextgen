package authoring

import (
	"fmt"
	"math"
	"regexp"
	"runtime/metrics"
	"strconv"
	"time"
)

// Limits is the budget of one evaluation (plans/stage5.md, decision 8): a limit for each stage.
// The child process is told them; the tool enforces the ones outside the child.
//
//	stage   limit                                         enforced by
//	read    Files files, FileBytes a file, ReadBytes in all  the child, as it reads (T0205)
//	run     Time, Depth, Heap of heap growth               the engine: its interrupt, its depth
//	                                                       limit, and a watchdog on the heap
//	                                                       (T0201, T0203, T0202)
//	child   Deadline, Memory, 256 tasks                    a cgroup on Linux; elsewhere the tool's
//	                                                       deadline and the child's own watchdog
//	                                                       (T0201, T0202, T0206)
//	result  Objects, Bytes, ErrBytes                       the child as the file declares, then
//	                                                       the tool, reading the pipes (T0204)
type Limits struct {
	Time      time.Duration `json:"time"`       // the run, on the clock: the engine's interrupt
	Depth     int           `json:"depth"`      // the run's call depth: the engine
	Heap      int64         `json:"heap"`       // the run's heap growth: the engine's interrupt, from a watchdog
	Deadline  time.Duration `json:"deadline"`   // the child as a whole, on the clock
	Memory    int64         `json:"memory"`     // the child as a whole
	Watchdog  bool          `json:"watchdog"`   // the child ends itself at Memory of heap: no cgroup does
	Files     int           `json:"files"`      // files read, the entry file included
	FileBytes int64         `json:"file_bytes"` // one file
	ReadBytes int64         `json:"read_bytes"` // every file read, in all
	Objects   int           `json:"objects"`    // objects declared: a changeset's changes
	Bytes     int64         `json:"bytes"`      // bytes declared: a changeset's entry
	ErrBytes  int64         `json:"err_bytes"`  // text on the child's error stream
}

// DefaultLimits are decision 8's defaults. The result limits are the server's own: a changeset
// holds at most 1,000 changes (P0602) and an entry at most 8 MiB (P0603).
var DefaultLimits = Limits{
	Time: 2 * time.Second, Depth: 2000, Heap: 256 << 20,
	Deadline: 10 * time.Second, Memory: 512 << 20,
	Files: 1000, FileBytes: 1 << 20, ReadBytes: 16 << 20,
	Objects: 1000, Bytes: 8 << 20, ErrBytes: 64 << 10,
}

// Tasks is the cgroup's pids.max: tasks, threads included, in the child's cgroup.
const Tasks = 256

// grace is how long the tool waits past the run's time limit for the engine's own interrupt
// before it ends the child: a built-in call the engine cannot interrupt runs on.
const grace = time.Second

// WithFlags is the default budget with --eval-time and --eval-memory applied. --eval-time sets
// the run's time limit and the child's deadline at five times it; --eval-memory sets the run's
// heap growth and the child's memory at twice it: decision 8's ratios. Either may only lower a
// limit: 0, a negative value and a value above the default are refused (see the build log).
func WithFlags(evalTime, evalMemory string) (Limits, error) {
	l := DefaultLimits
	if evalTime != "" {
		d, err := time.ParseDuration(evalTime)
		if err != nil {
			return l, fmt.Errorf("--eval-time %q: %v", evalTime, err)
		}
		if d <= 0 || d > DefaultLimits.Time {
			return l, fmt.Errorf("--eval-time %s: the run's time limit is more than 0 and at most %s, the default; a limit can be lowered, not raised", evalTime, DefaultLimits.Time)
		}
		l.Time, l.Deadline = d, 5*d
	}
	if evalMemory != "" {
		n, err := byteCount(evalMemory)
		if err != nil {
			return l, fmt.Errorf("--eval-memory %q: %v", evalMemory, err)
		}
		if n <= 0 || n > DefaultLimits.Heap {
			return l, fmt.Errorf("--eval-memory %s: the run's memory limit is more than 0 and at most %s, the default; a limit can be lowered, not raised", evalMemory, mib(DefaultLimits.Heap))
		}
		l.Heap, l.Memory = n, 2*n
	}
	return l, nil
}

var byteRE = regexp.MustCompile(`^(-?[0-9]+)(k|M|G|Ki|Mi|Gi)?$`)

// byteCount reads "64Mi", "1G" or a plain number of bytes.
func byteCount(s string) (int64, error) {
	m := byteRE.FindStringSubmatch(s)
	if m == nil {
		return 0, fmt.Errorf("not a byte count such as 64Mi or 128M")
	}
	n, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil {
		return 0, err
	}
	mult := map[string]int64{"": 1, "k": 1e3, "M": 1e6, "G": 1e9, "Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30}[m[2]]
	if n > math.MaxInt64/mult || n < math.MinInt64/mult {
		return 0, fmt.Errorf("too large")
	}
	return n * mult, nil
}

// mib renders bytes as MiB to a tenth: "263.4 MiB", "256 MiB".
func mib(n int64) string {
	return strconv.FormatFloat(math.Round(float64(n)/(1<<20)*10)/10, 'f', -1, 64) + " MiB"
}

// secs renders a duration as seconds to a hundredth: "2.01 s".
func secs(d time.Duration) string {
	return strconv.FormatFloat(math.Round(d.Seconds()*100)/100, 'f', -1, 64) + " s"
}

// heapBytes is the size of live and not yet collected objects on the Go heap. Unlike
// runtime.ReadMemStats it does not stop the world, so a watchdog can read it every millisecond.
func heapBytes() int64 {
	s := []metrics.Sample{{Name: "/memory/classes/heap/objects:bytes"}}
	metrics.Read(s)
	return int64(s[0].Value.Uint64())
}
