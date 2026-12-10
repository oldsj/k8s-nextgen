package authoring

// The evaluation runs in a child process (plans/stage5.md, slice 4): the same binary, started
// as `nextgen evaluate --child` with an empty environment and nothing but its three pipes. It
// is told the entry file, its folder, the kinds' names and the limits, on its standard input,
// and nothing else: it holds no token. It writes, one line each, the stage it enters and then
// the result on its standard output. The tool reads both pipes up to their limits, ends the
// child at the deadline, and turns each way the child can end into exactly one result: what it
// declared, or one or more refusals, each with a code, the stage, the limit, the value
// measured and what enforced it. A partial result is never used.

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/dop251/goja"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// childRequest is everything the child is told.
type childRequest struct {
	Entry  string        `json:"entry"`  // the entry file, as typed on the command line
	Folder string        `json:"folder"` // its folder, absolute
	Kinds  []PreludeKind `json:"kinds"`  // each kind's name and its function's name
	Limits Limits        `json:"limits"`
}

// frame is one line the child writes on its standard output: a stage it enters, or, last, the
// result.
type frame struct {
	Stage    string        `json:"stage,omitempty"` // read, run or result
	End      bool          `json:"end,omitempty"`
	Objects  []childObject `json:"objects,omitempty"`
	Refusals []Refusal     `json:"refusals,omitempty"`
}

// childObject is a declared object before lowering. Its fields are written by encodeValue, so
// that a reference stays a reference and a number keeps its digits.
type childObject struct {
	Kind    string              `json:"kind"`
	Name    string              `json:"name"`
	Fields  json.RawMessage     `json:"fields"`
	At      Position            `json:"at"`
	FieldAt map[string]Position `json:"field_at,omitempty"`
}

// exitOrphan is the child's exit when the tool is gone, or its own clock ran out.
const exitOrphan = 5

var errNoCgroup = errors.New("no cgroup")

// childStack is the most stack the child's goroutines may use: the engine's built-ins and the
// bundler recurse in Go, and a stack that grows without bound is memory the heap watchdog does
// not see. Past it the child crashes, and the tool reports T0206. 16 MiB holds a file at the
// call depth limit whose every call goes through a built-in, such as map, with room to spare.
const childStack = 16 << 20

// frames writes the child's frames, the last one once.
type frames struct {
	mu    sync.Mutex
	w     io.Writer
	cur   string
	ended bool
}

func (f *frames) stage(s string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.ended {
		return
	}
	f.cur = s
	b, _ := json.Marshal(frame{Stage: s})
	f.w.Write(append(b, '\n'))
}

func (f *frames) current() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.cur
}

// end writes the result. It reports false when a result was already written.
func (f *frames) end(fr frame) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.ended {
		return false
	}
	f.ended = true
	fr.End = true
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(fr); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen evaluate --child: the result cannot be written:", err)
		os.Exit(1)
	}
	f.w.Write(b.Bytes())
	return true
}

// ServeChild is `nextgen evaluate --child`: it reads one request on in, evaluates, writes its
// frames on out, and returns the exit code.
func ServeChild(in io.Reader, out io.Writer) int {
	debug.SetMaxStack(childStack)
	r := bufio.NewReaderSize(in, 64<<10)
	line, err := readLine(r, maxRequest)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen evaluate --child: no request on standard input:", err)
		return 1
	}
	var req childRequest
	dec := json.NewDecoder(bytes.NewReader(line))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen evaluate --child: the request:", err)
		return 1
	}
	// The child has no PWD, so its working directory reads as the real path while the tool's
	// may read through a link: the two folders are compared with links resolved.
	abs, err := filepath.Abs(req.Entry)
	if err != nil || !samePath(filepath.Dir(abs), req.Folder) {
		fmt.Fprintln(os.Stderr, "nextgen evaluate --child: the entry file is not in the folder named")
		return 1
	}
	// The child watches its parent: the tool holds the request pipe open until the child ends,
	// so the end of that pipe is the tool gone, even by SIGKILL. It watches its own clock too.
	go func() {
		io.Copy(io.Discard, r)
		os.Exit(exitOrphan)
	}()
	time.AfterFunc(req.Limits.Deadline+grace, func() { os.Exit(exitOrphan) })

	f := &frames{w: out}
	f.stage("read")
	var (
		vm      atomic.Pointer[goja.Runtime]
		base    atomic.Int64
		running atomic.Bool
	)
	go watchdog(f, req.Limits, &vm, &base, &running)
	objs, refusals := evaluate(req.Entry, req.Kinds, req.Limits, func(v *goja.Runtime) {
		base.Store(heapBytes())
		vm.Store(v)
		running.Store(true)
		f.stage("run")
	})
	running.Store(false)
	f.stage("result")
	fr := frame{Refusals: refusals}
	if len(refusals) == 0 {
		for _, d := range objs {
			fields, err := encodeValue(d.fields)
			if err != nil {
				fr.Refusals = append(fr.Refusals, refuse("T0103", map[string]string{"error": fmt.Sprintf("%s: %v", d.name, err)}, d.at))
				break
			}
			fr.Objects = append(fr.Objects, childObject{Kind: d.kind, Name: d.name, Fields: fields, At: d.at, FieldAt: d.fieldAt})
		}
	}
	if len(fr.Refusals) > 0 {
		fr.Objects = nil
	}
	f.end(fr)
	return 0
}

// maxRequest is the longest request the child reads, and the tool sends: the request carries
// each kind's name and its function's name, so 16 MiB is some 150,000 kinds with names of 50
// bytes. A request past it is an error before any child starts.
const maxRequest = 16 << 20

// readLine reads one line of at most max bytes, its end of line included.
func readLine(r *bufio.Reader, max int) ([]byte, error) {
	var line []byte
	for {
		chunk, err := r.ReadSlice('\n')
		line = append(line, chunk...)
		if len(line) > max {
			return nil, fmt.Errorf("the request is longer than %s", mib(int64(max)))
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		return line, err
	}
}

func samePath(a, b string) bool {
	ra, err1 := filepath.EvalSymlinks(a)
	rb, err2 := filepath.EvalSymlinks(b)
	return err1 == nil && err2 == nil && ra == rb
}

// watchdog reads the heap every millisecond. During the run, growth past the run's limit
// interrupts the engine, which stops at the line that was running. Where no cgroup bounds the
// child, a heap past the child's limit, which the engine could not stop inside a built-in
// call, ends the child with a refusal.
//
// The heap it reads is the Go heap's count of allocated objects: garbage the collector has not
// freed yet counts, and so does memory allocated and not yet written, which is not resident.
// Each refusal says so. A file that keeps half the run's limit, with garbage beside it, passes
// (half-kept.ts, step 4.3). Two ways to count less garbage were tried and dropped: collecting
// before stopping, and collecting more often. Both let one fast allocation, such as an array
// that doubles, reach the child's own limit before the run's.
func watchdog(f *frames, lim Limits, vm *atomic.Pointer[goja.Runtime], base *atomic.Int64, running *atomic.Bool) {
	interrupted := false
	for range time.Tick(time.Millisecond) {
		h := heapBytes()
		if running.Load() && !interrupted {
			if g := h - base.Load(); g > lim.Heap {
				vm.Load().Interrupt(memoryStop{g})
				interrupted = true
			}
		}
		if lim.Watchdog && h > lim.Memory {
			r := refuse("T0202", map[string]string{"stage": f.current(), "limit": strconv.FormatInt(lim.Memory, 10),
				"measured": "heap " + mib(h) + " allocated (the Go heap's count of allocated objects, not resident memory)", "enforced": enforcedWatchdog}, Position{})
			if f.end(frame{Refusals: []Refusal{r}}) {
				os.Exit(0)
			}
			return
		}
	}
}

const (
	enforcedWatchdog = "the child's watchdog (approximate: no cgroup on this machine)"
	enforcedDeadline = "the tool's deadline"
	enforcedCgKill   = "the cgroup's kill at the deadline"
	enforcedCgroup   = "the cgroup"
	enforcedTool     = "the tool"
)

// encodeValue writes a declared value as JSON that decodeValue reads back exactly: a list is an
// array, a map is {"m": {...}}, a reference is {"r": {...}}, a number keeps its digits.
func encodeValue(v any) (json.RawMessage, error) {
	var b bytes.Buffer
	if err := encodeTo(&b, v); err != nil {
		return nil, err
	}
	return b.Bytes(), nil
}

func encodeTo(b *bytes.Buffer, v any) error {
	switch x := v.(type) {
	case []any:
		b.WriteByte('[')
		for i, e := range x {
			if i > 0 {
				b.WriteByte(',')
			}
			if err := encodeTo(b, e); err != nil {
				return err
			}
		}
		b.WriteByte(']')
		return nil
	case map[string]any:
		b.WriteString(`{"m":{`)
		for i, k := range sortedKeys(x) {
			if i > 0 {
				b.WriteByte(',')
			}
			kb, _ := marshal(k)
			b.Write(kb)
			b.WriteByte(':')
			if err := encodeTo(b, x[k]); err != nil {
				return err
			}
		}
		b.WriteString(`}}`)
		return nil
	case Ref:
		type ref struct {
			Kind     string `json:"kind"`
			Name     string `json:"name"`
			Declared bool   `json:"declared"`
		}
		rb, err := json.Marshal(struct {
			R ref `json:"r"`
		}{ref(x)})
		b.Write(rb)
		return err
	}
	raw, err := marshal(v)
	b.Write(raw)
	return err
}

// decodeValue reads what encodeValue wrote.
func decodeValue(raw json.RawMessage) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, err
	}
	return unwrap(v)
}

func unwrap(v any) (any, error) {
	switch x := v.(type) {
	case []any:
		for i := range x {
			e, err := unwrap(x[i])
			if err != nil {
				return nil, err
			}
			x[i] = e
		}
		return x, nil
	case map[string]any:
		if m, ok := x["m"].(map[string]any); ok && len(x) == 1 {
			for k := range m {
				e, err := unwrap(m[k])
				if err != nil {
					return nil, err
				}
				m[k] = e
			}
			return m, nil
		}
		if r, ok := x["r"].(map[string]any); ok && len(x) == 1 {
			kind, _ := r["kind"].(string)
			name, _ := r["name"].(string)
			decl, _ := r["declared"].(bool)
			return Ref{Kind: kind, Name: name, Declared: decl}, nil
		}
		return nil, errors.New("a value the child wrote is neither a map nor a reference")
	}
	return v, nil
}

// Evaluate evaluates the source file at entry, the path as typed on the command line, against
// the kinds the tenant sees, in a child process under the budget lim. It returns the objects
// the file declares, in the order declared, or the refusals that stop it. It deletes nothing:
// a source file evaluates to puts. err is ctx's when ctx ended the evaluation, and an error
// when the child could not be started.
func Evaluate(ctx context.Context, entry string, krs []kinds.KindRev, lim Limits) ([]Object, []Refusal, error) {
	abs, err := filepath.Abs(entry)
	if err != nil {
		return nil, nil, err
	}
	// An entry that is not a regular file is refused before anything opens it: opening a FIFO
	// waits for a writer, outside every deadline. Stat opens nothing.
	if st, err := os.Stat(entry); err == nil && !st.Mode().IsRegular() {
		return nil, []Refusal{refuse("T0101", map[string]string{"problem": entry + " cannot be read: it is not a regular file"}, Position{File: entry})}, nil
	}
	exe, err := os.Executable()
	if err != nil {
		return nil, nil, fmt.Errorf("the tool cannot find its own binary to evaluate in: %w", err)
	}
	cg := newCgroup(lim)
	defer cg.remove()
	lim.Watchdog = cg == nil
	req := childRequest{Entry: entry, Folder: filepath.Dir(abs), Kinds: KindNames(krs), Limits: lim}
	reqLine, err := json.Marshal(req)
	if err != nil {
		return nil, nil, err
	}
	reqLine = append(reqLine, '\n')
	if len(reqLine) > maxRequest {
		return nil, nil, fmt.Errorf("the kinds this tenant sees make a request of %s for the evaluating process, more than its limit of %s", mib(int64(len(reqLine))), mib(maxRequest))
	}
	if err := closeInherited(); err != nil {
		return nil, nil, err
	}

	cmd := exec.Command(exe, "evaluate", "--child")
	cmd.Env = []string{} // not nil, which would pass the tool's environment, its token included
	// A process group of its own: Ctrl-C at the terminal reaches the tool, which ends the child.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cg.attach(cmd.SysProcAttr)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, nil, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, nil, err
	}
	trace(cmd, cg, reqLine)
	start := time.Now()
	if err := cmd.Start(); err != nil {
		return nil, nil, fmt.Errorf("the tool cannot start its evaluating process: %w", err)
	}
	// The request pipe stays open until the child has ended: its end tells the child the tool
	// is gone.
	stdin.Write(reqLine)
	defer stdin.Close()

	c := &childRun{cmd: cmd, cg: cg, lim: lim, start: start, stage: "start"}
	deadline := time.AfterFunc(lim.Deadline, func() { c.kill(killDeadline) })
	defer deadline.Stop()
	exited := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			c.kill(killCancelled)
		case <-exited:
		}
	}()
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); c.readFrames(stdout) }()
	go func() { defer wg.Done(); c.readErrors(stderr) }()
	wg.Wait()
	werr := cmd.Wait()
	c.mu.Lock()
	c.exited = true
	c.mu.Unlock()
	close(exited)
	c.stopRun()
	return c.outcome(ctx, krs, werr)
}

type killReason int

const (
	killNone killReason = iota
	killDeadline
	killRunDeadline
	killResult
	killErrors
	killCancelled
	killAfterResult // it wrote more after its result, or a line that is not a frame
	killLingered    // it did not exit within resultExit of its result
)

// resultExit is how long the child has to exit once its result is read. A child ends a few
// milliseconds after writing it; one that stays is ended, and its result is not used. The
// deadline still holds: the tool never waits past it.
const resultExit = time.Second

// closeInherited marks every descriptor above 2 close-on-exec before a child starts, so that
// the child holds its three pipes and the descriptors its own runtime opens, and nothing else.
// Go opens its own files close-on-exec; a descriptor the tool was started with, as a shell's
// `exec 9<FILE` leaves one, is not, and would pass to the child. /dev/fd lists the process's
// own descriptors on Linux and macOS.
func closeInherited() error {
	d, err := os.Open("/dev/fd")
	if err != nil {
		return fmt.Errorf("the tool cannot list its open files before it starts its evaluating process: %w", err)
	}
	names, err := d.Readdirnames(-1)
	d.Close()
	if err != nil {
		return fmt.Errorf("the tool cannot list its open files before it starts its evaluating process: %w", err)
	}
	for _, n := range names {
		if fd, err := strconv.Atoi(n); err == nil && fd > 2 {
			syscall.CloseOnExec(fd)
		}
	}
	return nil
}

// childRun is one child as the tool sees it.
type childRun struct {
	cmd   *exec.Cmd
	cg    *cgroup
	lim   Limits
	start time.Time

	mu       sync.Mutex
	reason   killReason
	killedAt time.Time
	stage    string    // the last stage the child entered
	runStart time.Time // when the child said its run began
	runTimer *time.Timer
	exitWait *time.Timer // resultExit, from the result
	exited   bool        // the tool has waited for the child
	after    bool        // it wrote more after its result
	notFrame bool        // it wrote a line that is not a frame
	final    []byte      // the result frame, whole
	read     int64       // bytes read from its standard output
	errText  []byte      // its error stream, up to the limit
}

// kill ends the child, once, and records why. With a cgroup the kernel ends every process in it.
func (c *childRun) kill(why killReason) {
	c.mu.Lock()
	if c.reason != killNone || c.exited {
		c.mu.Unlock()
		return
	}
	c.reason, c.killedAt = why, time.Now()
	c.mu.Unlock()
	if c.cg.kill() != nil {
		syscall.Kill(-c.cmd.Process.Pid, syscall.SIGKILL)
		c.cmd.Process.Kill()
	}
}

func (c *childRun) stopRun() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.runTimer != nil {
		c.runTimer.Stop()
	}
	if c.exitWait != nil {
		c.exitWait.Stop()
	}
}

// maxFrames is how much the tool reads from the child's standard output: the result's limit
// twice over, for JSON's escapes, and a mebibyte for positions and stages.
func (c *childRun) maxFrames() int64 { return 2*c.lim.Bytes + 1<<20 }

// readFrames reads the child's standard output to its end, or to the limit, when it ends the
// child.
func (c *childRun) readFrames(r io.Reader) {
	br := bufio.NewReaderSize(r, 64<<10)
	var cur []byte
	for {
		chunk, err := br.ReadSlice('\n')
		c.mu.Lock()
		c.read += int64(len(chunk))
		over := c.read > c.maxFrames()
		c.mu.Unlock()
		if over {
			c.kill(killResult)
			io.Copy(io.Discard, br)
			return
		}
		cur = append(cur, chunk...)
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if err != nil {
			// A line with no end is a partial frame: no result, or more after the result.
			if len(cur) > 0 {
				c.mu.Lock()
				done := c.final != nil
				c.after = c.after || done
				c.mu.Unlock()
				if done {
					c.kill(killAfterResult)
				}
			}
			return
		}
		c.frame(cur)
		cur = nil
	}
}

// frame takes one line. The result is the last frame: a byte after it, or a line that is not
// a frame, ends the child, and its result is not used.
func (c *childRun) frame(line []byte) {
	var fr frame
	bad := json.Unmarshal(line, &fr) != nil
	c.mu.Lock()
	defer c.mu.Unlock()
	switch {
	case c.final != nil:
		c.after = true
		go c.kill(killAfterResult)
		return
	case bad:
		c.notFrame = true
		go c.kill(killAfterResult)
		return
	case fr.End:
		c.final = append([]byte(nil), line...)
		if c.runTimer != nil {
			c.runTimer.Stop()
		}
		c.exitWait = time.AfterFunc(resultExit, func() { c.kill(killLingered) })
		return
	}
	c.stage = fr.Stage
	switch fr.Stage {
	case "run":
		// The engine's interrupt stops the run at its time limit, between instructions. A
		// built-in call it cannot interrupt runs on: the tool ends the child a second later.
		c.runStart = time.Now()
		c.runTimer = time.AfterFunc(c.lim.Time+grace, func() { c.kill(killRunDeadline) })
	case "result":
		if c.runTimer != nil {
			c.runTimer.Stop()
		}
	}
}

// readErrors keeps the child's error stream up to its limit. Past it the child is ended: a
// source file cannot write there, so it is the runtime's own report, of a crash.
func (c *childRun) readErrors(r io.Reader) {
	buf := make([]byte, 32<<10)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			c.mu.Lock()
			room := c.lim.ErrBytes - int64(len(c.errText))
			over := int64(n) > room
			if over {
				n = int(max(room, 0))
			}
			c.errText = append(c.errText, buf[:n]...)
			c.mu.Unlock()
			if over {
				c.kill(killErrors)
				io.Copy(io.Discard, r)
				return
			}
		}
		if err != nil {
			return
		}
	}
}

// outcome turns the way the child ended into exactly one result.
func (c *childRun) outcome(ctx context.Context, krs []kinds.KindRev, werr error) ([]Object, []Refusal, error) {
	c.mu.Lock()
	reason, stage, final, after, notFrame := c.reason, c.stage, c.final, c.after, c.notFrame
	elapsed := c.killedAt.Sub(c.start)
	runFor := c.killedAt.Sub(c.runStart)
	c.mu.Unlock()
	if reason == killCancelled {
		return nil, nil, ctx.Err()
	}
	one := func(code string, facts map[string]string) ([]Object, []Refusal, error) {
		return nil, []Refusal{refuse(code, facts, Position{})}, nil
	}
	if n := c.cg.oomKills(); n > 0 {
		measured := "oom_kill " + strconv.FormatInt(n, 10)
		if p := c.cg.peak(); p > 0 {
			measured = "peak " + mib(p) + ", " + measured
		}
		return one("T0202", map[string]string{"stage": stage, "limit": strconv.FormatInt(c.lim.Memory, 10),
			"measured": measured, "enforced": enforcedCgroup})
	}
	// Output that breaks the protocol is the child's fault whatever else happened: nothing it
	// wrote is used.
	switch {
	case after:
		return one("T0206", map[string]string{"how": "it wrote more after its result, and the tool ended it; neither is used",
			"stage": "result", "enforced": enforcedTool, "last": c.lastError()})
	case notFrame:
		return one("T0206", map[string]string{"how": "it wrote a line that is not a frame, and the tool ended it",
			"stage": stage, "enforced": enforcedTool, "last": c.lastError()})
	case reason == killLingered:
		return one("T0206", map[string]string{"how": "it did not exit within " + secs(resultExit) + " of its result, and the tool ended it; the result is not used",
			"stage": "result", "enforced": enforcedTool, "last": c.lastError()})
	}
	enforced := enforcedDeadline
	if c.cg != nil {
		enforced = enforcedCgKill
	}
	switch reason {
	case killRunDeadline:
		return one("T0201", map[string]string{"stage": "run", "limit": strconv.FormatInt(c.lim.Time.Milliseconds(), 10),
			"measured": secs(runFor) + "; the engine could not interrupt it", "enforced": enforced})
	case killDeadline:
		return one("T0201", map[string]string{"stage": stage + ", the child as a whole", "limit": strconv.FormatInt(c.lim.Deadline.Milliseconds(), 10),
			"measured": secs(elapsed), "enforced": enforced})
	case killResult:
		return one("T0204", map[string]string{"what": "the result it wrote", "stage": stage, "limit": mib(c.maxFrames()),
			"measured": "more than " + mib(c.maxFrames()), "enforced": enforcedTool})
	case killErrors:
		return one("T0206", map[string]string{"how": "it wrote more than " + mib(c.lim.ErrBytes) + " on its error stream, and the tool ended it",
			"stage": stage, "enforced": enforcedTool, "last": c.lastError()})
	}
	if final != nil && werr == nil {
		return c.result(final, krs)
	}
	how := "it exited with no result"
	if werr != nil {
		how = werr.Error()
		var ee *exec.ExitError
		if errors.As(werr, &ee) {
			if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				how = "it was killed by " + ws.Signal().String() + ", not by the tool"
			} else {
				how = "it exited with status " + strconv.Itoa(ee.ExitCode())
			}
		}
		if final == nil {
			how += ", with no result"
		} else {
			how += ", after a result, which is not used"
		}
	}
	return one("T0206", map[string]string{"how": how, "stage": stage, "enforced": enforcedTool, "last": c.lastError()})
}

// lastError is the line of the child's error stream that says why it ended: the first that
// starts "fatal error:" or "panic:", as the Go runtime writes them, or else the last line that
// is not blank. It is cut at 200 bytes.
func (c *childRun) lastError() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	lines := strings.Split(strings.TrimSpace(string(c.errText)), "\n")
	pick := ""
	for _, l := range lines {
		if l = strings.TrimSpace(l); strings.HasPrefix(l, "fatal error:") || strings.HasPrefix(l, "panic:") {
			pick = l
			break
		}
	}
	for i := len(lines) - 1; i >= 0 && pick == ""; i-- {
		pick = strings.TrimSpace(lines[i])
	}
	if len(pick) > 200 {
		pick = pick[:200]
	}
	return pick
}

// result reads the child's result, lowers it, and checks it against the result's limits.
func (c *childRun) result(final []byte, krs []kinds.KindRev) ([]Object, []Refusal, error) {
	var fr frame
	if err := json.Unmarshal(final, &fr); err != nil {
		return nil, []Refusal{refuse("T0206", map[string]string{"how": "its result cannot be read: " + err.Error(), "stage": "result", "enforced": enforcedTool}, Position{})}, nil
	}
	if len(fr.Refusals) > 0 {
		out := make([]Refusal, 0, len(fr.Refusals))
		for _, r := range fr.Refusals {
			if !toolCode(r.Code) {
				code := r.Code
				if len(code) > 40 {
					code = code[:40]
				}
				return nil, []Refusal{refuse("T0206", map[string]string{"how": "its result holds a refusal with a code the tool does not give: " + code,
					"stage": "result", "enforced": enforcedTool}, Position{})}, nil
			}
			out = append(out, r.shown())
		}
		return nil, out, nil
	}
	if len(fr.Objects) > c.lim.Objects {
		return nil, []Refusal{refuse("T0204", map[string]string{"what": "the objects it declared", "stage": "result",
			"limit": count(c.lim.Objects, "objects"), "measured": count(len(fr.Objects), "objects"), "enforced": enforcedTool}, Position{})}, nil
	}
	var ds []*declared
	for _, o := range fr.Objects {
		v, err := decodeValue(o.Fields)
		m, ok := v.(map[string]any)
		if err != nil || !ok {
			return nil, []Refusal{refuse("T0206", map[string]string{"how": "its result cannot be read", "stage": "result", "enforced": enforcedTool}, Position{})}, nil
		}
		fieldAt := o.FieldAt
		if fieldAt == nil {
			fieldAt = map[string]Position{}
		}
		ds = append(ds, &declared{kind: o.Kind, name: o.Name, fields: m, at: o.At, fieldAt: fieldAt})
	}
	objs, refusals := lower(ds, krs)
	if len(refusals) > 0 {
		return nil, refusals, nil
	}
	var n int64
	for _, o := range objs {
		for k, f := range o.Fields {
			n += int64(len(k) + len(f))
		}
	}
	if n > c.lim.Bytes {
		return nil, []Refusal{refuse("T0204", map[string]string{"what": "the bytes it declared", "stage": "result",
			"limit": mib(c.lim.Bytes), "measured": mib(n), "enforced": enforcedTool}, Position{})}, nil
	}
	return objs, nil, nil
}

// trace writes, when NEXTGEN_EVAL_TRACE names a file, what the child is started with: its
// command line, its environment, the files it inherits beyond its three pipes, its cgroup and
// the request it is sent. It is how a check shows the child holds no token.
func trace(cmd *exec.Cmd, cg *cgroup, req []byte) {
	p := os.Getenv("NEXTGEN_EVAL_TRACE")
	if p == "" {
		return
	}
	t := struct {
		Args       []string        `json:"args"`
		Env        []string        `json:"env"`
		ExtraFiles int             `json:"extra_files"`
		Cgroup     string          `json:"cgroup"`
		Request    json.RawMessage `json:"request"`
	}{cmd.Args, cmd.Env, len(cmd.ExtraFiles), cg.name(), bytes.TrimSpace(req)}
	b, _ := json.MarshalIndent(t, "", "  ")
	os.WriteFile(p, append(b, '\n'), 0o600)
}
