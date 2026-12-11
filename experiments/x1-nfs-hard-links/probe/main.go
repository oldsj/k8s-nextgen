// x1probe does one file operation per call and prints one line per result. The same static
// binary runs as a plain host process and inside a runsc sandbox, so the two can be compared on
// one NFS mount. Times are Unix nanoseconds from CLOCK_REALTIME, taken after the call returned.
package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: x1probe OP ARGS (see the source)")
		os.Exit(2)
	}
	op, a := os.Args[1], os.Args[2:]
	switch op {
	case "sleep": // the sandbox's main process
		for {
			time.Sleep(time.Hour)
		}
	case "now":
		fmt.Printf("ns=%d\n", now())
	case "write": // write PATH TEXT: create or truncate, write, fsync, close
		f, err := os.OpenFile(a[0], os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
		if err != nil {
			out("write", a[0], err)
			return
		}
		_, werr := f.WriteString(a[1])
		serr := f.Sync()
		cerr := f.Close()
		fmt.Printf("write %s write=%s fsync=%s close=%s ns=%d\n", a[0], en(werr), en(serr), en(cerr), now())
	case "append": // append PATH TEXT: open for append, write, close (close sends it to the server)
		f, err := os.OpenFile(a[0], os.O_APPEND|os.O_WRONLY, 0)
		if err != nil {
			out("append", a[0], err)
			return
		}
		_, werr := f.WriteString(a[1])
		cerr := f.Close()
		fmt.Printf("append %s write=%s close=%s ns=%d\n", a[0], en(werr), en(cerr), now())
	case "link":
		out("link", a[0]+" "+a[1], os.Link(a[0], a[1]))
	case "rename":
		out("rename", a[0]+" "+a[1], os.Rename(a[0], a[1]))
	case "unlink":
		out("unlink", a[0], syscall.Unlink(a[0]))
	case "mkdir":
		out("mkdir", a[0], os.Mkdir(a[0], 0o755))
	case "rmall":
		out("rmall", a[0], os.RemoveAll(a[0]))
	case "stat":
		for _, p := range a {
			fmt.Println(statLine(p))
		}
	case "cat":
		b, err := os.ReadFile(a[0])
		if err != nil {
			out("cat", a[0], err)
			return
		}
		fmt.Printf("cat %s data=%q\n", a[0], b)
	case "ls": // every name, dot names included
		es, err := os.ReadDir(a[0])
		if err != nil {
			out("ls", a[0], err)
			return
		}
		var ns []string
		for _, e := range es {
			ns = append(ns, e.Name())
		}
		sort.Strings(ns)
		fmt.Printf("ls %s n=%d [%s]\n", a[0], len(ns), strings.Join(ns, " "))
	case "hold": // hold PATH MS: open, wait, read through the descriptor, close
		f, err := os.Open(a[0])
		if err != nil {
			out("hold-open", a[0], err)
			return
		}
		fmt.Printf("hold opened %s %s ns=%d\n", a[0], fstatLine(f), now())
		time.Sleep(ms(a[1]))
		b := make([]byte, 4096)
		n, rerr := f.ReadAt(b, 0)
		if rerr == io.EOF {
			rerr = nil
		}
		fmt.Printf("hold read-after %s read=%s data=%q %s\n", a[0], en(rerr), b[:n], fstatLine(f))
		fmt.Printf("hold close %s close=%s ns=%d\n", a[0], en(f.Close()), now())
	case "waitstat": // waitstat PATH exists|gone|nlink=N|size=N TIMEOUT_MS: poll stat every millisecond
		waitFor(a[0], a[2], func() (bool, string) { return statMatch(a[0], a[1]) })
	case "waitcat": // waitcat PATH TEXT TIMEOUT_MS: poll open, read, close every millisecond
		waitFor(a[0], a[2], func() (bool, string) {
			b, err := os.ReadFile(a[0])
			if err != nil {
				return false, en(err)
			}
			return string(b) == a[1], fmt.Sprintf("%q", b)
		})
	case "watch": // watch DIR MS: inotify on DIR
		watch(a[0], ms(a[1]))
	case "lock": // lock PATH fcntl|flock MS: take an exclusive lock, hold it, release it
		f, err := os.OpenFile(a[0], os.O_RDWR, 0)
		if err != nil {
			out("lock", a[0], err)
			return
		}
		err = lock(f, a[1], true)
		fmt.Printf("lock %s %s got=%s ns=%d\n", a[1], a[0], en(err), now())
		time.Sleep(ms(a[2]))
		f.Close()
		fmt.Printf("lock %s %s released ns=%d\n", a[1], a[0], now())
	case "trylock": // trylock PATH fcntl|flock: take it without waiting
		f, err := os.OpenFile(a[0], os.O_RDWR, 0)
		if err != nil {
			out("trylock", a[0], err)
			return
		}
		err = lock(f, a[1], false)
		f.Close()
		fmt.Printf("trylock %s %s got=%s\n", a[1], a[0], en(err))
	case "fill": // fill PATH MiB [nosync]: write until done or refused, then fsync (unless nosync) and close
		f, err := os.OpenFile(a[0], os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
		if err != nil {
			out("fill", a[0], err)
			return
		}
		n, _ := strconv.Atoi(a[1])
		buf := make([]byte, 1<<20)
		var werr error
		wrote := 0
		for i := 0; i < n && werr == nil; i++ {
			_, werr = f.Write(buf)
			if werr == nil {
				wrote++
			}
		}
		sync := "skipped"
		if len(a) < 3 || a[2] != "nosync" {
			sync = en(f.Sync())
		}
		cerr := f.Close()
		fmt.Printf("fill %s wrote_mib=%d write=%s fsync=%s close=%s\n", a[0], wrote, en(werr), sync, en(cerr))
	default:
		fmt.Fprintln(os.Stderr, "unknown op", op)
		os.Exit(2)
	}
}

func now() int64 { return time.Now().UnixNano() }

func ms(s string) time.Duration { n, _ := strconv.Atoi(s); return time.Duration(n) * time.Millisecond }

func out(op, what string, err error) { fmt.Printf("%s %s %s ns=%d\n", op, what, en(err), now()) }

// en names an error by its errno where there is one.
func en(err error) string {
	if err == nil {
		return "ok"
	}
	var e syscall.Errno
	if errors.As(err, &e) {
		if n, ok := names[e]; ok {
			return n
		}
		return fmt.Sprintf("errno%d", int(e))
	}
	return strconv.Quote(err.Error())
}

var names = map[syscall.Errno]string{
	syscall.ENOENT: "ENOENT", syscall.EEXIST: "EEXIST", syscall.EPERM: "EPERM", syscall.EACCES: "EACCES",
	syscall.ESTALE: "ESTALE", syscall.ENOTEMPTY: "ENOTEMPTY", syscall.EXDEV: "EXDEV", syscall.EBUSY: "EBUSY",
	syscall.EAGAIN: "EAGAIN", syscall.ENOSPC: "ENOSPC", syscall.EDQUOT: "EDQUOT", syscall.EIO: "EIO",
	syscall.EINVAL: "EINVAL", syscall.ENOLCK: "ENOLCK", syscall.EBADF: "EBADF", syscall.ENOSYS: "ENOSYS",
	syscall.EOPNOTSUPP: "EOPNOTSUPP", syscall.EROFS: "EROFS", syscall.EMLINK: "EMLINK", syscall.EISDIR: "EISDIR",
}

func statLine(p string) string {
	var st syscall.Stat_t
	if err := syscall.Stat(p, &st); err != nil {
		return fmt.Sprintf("stat %s err=%s", p, en(err))
	}
	return fmt.Sprintf("stat %s ino=%d nlink=%d size=%d uid=%d gid=%d", p, st.Ino, st.Nlink, st.Size, st.Uid, st.Gid)
}

func fstatLine(f *os.File) string {
	var st syscall.Stat_t
	if err := syscall.Fstat(int(f.Fd()), &st); err != nil {
		return "fstat=" + en(err)
	}
	return fmt.Sprintf("ino=%d nlink=%d size=%d", st.Ino, st.Nlink, st.Size)
}

func statMatch(p, want string) (bool, string) {
	var st syscall.Stat_t
	err := syscall.Stat(p, &st)
	switch {
	case want == "exists":
		return err == nil, en(err)
	case want == "gone":
		return errors.Is(err, syscall.ENOENT), en(err)
	case err != nil:
		return false, en(err)
	case strings.HasPrefix(want, "nlink="):
		return fmt.Sprint(st.Nlink) == want[6:], fmt.Sprintf("nlink=%d", st.Nlink)
	case strings.HasPrefix(want, "size="):
		return fmt.Sprint(st.Size) == want[5:], fmt.Sprintf("size=%d", st.Size)
	}
	return false, "bad condition " + want
}

// waitFor polls until match is true or the time is up, and prints when it was first seen.
func waitFor(p, timeout string, match func() (bool, string)) {
	start := now()
	end := start + int64(ms(timeout))
	polls := 0
	ok, last := match()
	fmt.Printf("wait %s started first=%s match=%v ns=%d\n", p, last, ok, start)
	for {
		polls++
		ok, last := match()
		t := now()
		if ok {
			fmt.Printf("wait %s seen ns=%d start_ns=%d polls=%d\n", p, t, start, polls)
			return
		}
		if t > end {
			fmt.Printf("wait %s timeout last=%s start_ns=%d polls=%d\n", p, last, start, polls)
			return
		}
		time.Sleep(time.Millisecond)
	}
}

func lock(f *os.File, kind string, wait bool) error {
	fd := int(f.Fd())
	if kind == "flock" {
		how := syscall.LOCK_EX
		if !wait {
			how |= syscall.LOCK_NB
		}
		return syscall.Flock(fd, how)
	}
	lk := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: 0, Start: 0, Len: 0}
	cmd := syscall.F_SETLKW
	if !wait {
		cmd = syscall.F_SETLK
	}
	return syscall.FcntlFlock(uintptr(fd), cmd, &lk)
}

func watch(dir string, d time.Duration) {
	fd, err := syscall.InotifyInit1(syscall.IN_NONBLOCK)
	if err != nil {
		out("watch", dir, err)
		return
	}
	mask := uint32(syscall.IN_CREATE | syscall.IN_DELETE | syscall.IN_MOVED_FROM | syscall.IN_MOVED_TO |
		syscall.IN_ATTRIB | syscall.IN_MODIFY | syscall.IN_CLOSE_WRITE)
	if _, err := syscall.InotifyAddWatch(fd, dir, mask); err != nil {
		out("watch", dir, err)
		return
	}
	fmt.Printf("watch %s armed ns=%d\n", dir, now())
	end := time.Now().Add(d)
	buf := make([]byte, 64<<10)
	count := 0
	for time.Now().Before(end) {
		n, err := syscall.Read(fd, buf)
		if err != nil || n <= 0 {
			time.Sleep(2 * time.Millisecond)
			continue
		}
		for off := 0; off+syscall.SizeofInotifyEvent <= n; {
			ev := (*syscall.InotifyEvent)(unsafe.Pointer(&buf[off]))
			nb := buf[off+syscall.SizeofInotifyEvent : off+syscall.SizeofInotifyEvent+int(ev.Len)]
			fmt.Printf("watch event name=%s mask=%#x ns=%d\n", strings.TrimRight(string(nb), "\x00"), ev.Mask, now())
			count++
			off += syscall.SizeofInotifyEvent + int(ev.Len)
		}
	}
	fmt.Printf("watch %s events=%d\n", dir, count)
}
