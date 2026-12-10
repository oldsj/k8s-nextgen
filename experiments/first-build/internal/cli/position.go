package cli

// The source position under a diagnosis (plans/stage5.md, slice 3). The view and explain give
// the position kept on the revision a diagnosis is about, as "path:line". The tool prints it
// under the diagnosis's first line, as the design sketch draws it, with the text of that line
// read from the file on this machine when the file can be tied to the position:
//
//	error[R0102] crash exits on start: code 1 after 0.1 s, before it was ever ready
//	  --> examples/stage5/broken.ts:19   export const crash = workload("crash", sleeper({ ports: [{ port: 8080 }] }));
//
// The stored path and line are text the writer chose, and the server checks neither. So the
// path is printed escaped and cut at 256 bytes, and the rule for the text is this: the text
// is shown only when the stored path names a .ts file that, once links are resolved, is a
// regular file inside the directory the command runs in, and the stored line holds a call
// that declares this object, the kind's function or declare() with the kind, with the
// object's name as the call's name argument. Any other file, a JSON changeset included, gets
// the position alone, so a stored position cannot make the tool print a line of the reader's
// own files, such as a key in a registry login.

import (
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"unicode/utf8"

	"github.com/oldsj/k8s-nextgen/internal/authoring"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// maxDeclaredFile is the most of a file read to find one line: a changeset's entry is at most
// 8 MiB, and a source file at most 1 MiB.
const maxDeclaredFile = 8 << 20

// maxShownPath is the most of a stored path printed, in bytes, before it is cut.
const maxShownPath = 256

// declaredLine is "--> PATH:LINE   TEXT" for a diagnosis's source position decl, of the object
// of kind kind named name, or "" when decl is empty. TEXT is left out when the rule above
// refuses it.
func declaredLine(decl, kind, name string) string {
	if decl == "" {
		return ""
	}
	l := "--> " + shownPosition(decl)
	if t := declaredText(decl, kind, name); t != "" {
		l += "   " + authoring.ShownLine(t)
	}
	return l
}

// shownPosition is a stored position as printed: escaped, with a path longer than
// maxShownPath bytes cut before a character and marked with "...".
func shownPosition(decl string) string {
	path, line := decl, ""
	if i := strings.LastIndexByte(decl, ':'); i >= 0 {
		path, line = decl[:i], decl[i:]
	}
	if len(path) > maxShownPath {
		i := maxShownPath
		for i > 0 && !utf8.RuneStart(path[i]) {
			i--
		}
		path = path[:i] + "..."
	}
	return authoring.PrintableLine(path + line)
}

// declaredText is the line decl names, trimmed, or "" when the rule above refuses it.
func declaredText(decl, kind, name string) string {
	i := strings.LastIndexByte(decl, ':')
	if i <= 0 || name == "" || kind == "" {
		return ""
	}
	path := decl[:i]
	n, err := strconv.Atoi(decl[i+1:])
	if err != nil || n < 1 || !strings.HasSuffix(path, ".ts") || filepath.IsAbs(path) || filepath.VolumeName(path) != "" {
		return ""
	}
	b, ok := readInside(path)
	if !ok {
		return ""
	}
	t, ok := authoring.SourceLine(b, n)
	if !ok || !declaresObject(t, kind, name) {
		return ""
	}
	return t
}

// declaresObject says whether a line of a source file holds a call that declares the object:
// fn("NAME" or declare("KIND", "NAME", where fn is the kind's function, the call is not a
// method's (no letter, digit, _, $ or . before it), the strings are in one kind of quotes,
// and the name argument is followed by , or ). broken.ts's form, workload("crash",
// sleeper({ ... })), is such a call.
func declaresObject(line, kind, name string) bool {
	var heads []string
	if fn, ok := authoring.FuncName(kinds.KindRev{Name: kind, Class: kinds.Declared}); ok {
		heads = append(heads, regexp.QuoteMeta(fn)+`\(\s*`)
	}
	for _, q := range []string{`"`, `'`, "`"} {
		heads = append(heads, `declare\(\s*`+q+regexp.QuoteMeta(kind)+q+`\s*,\s*`)
	}
	for _, h := range heads {
		for _, q := range []string{`"`, `'`, "`"} {
			re := regexp.MustCompile(`(^|[^A-Za-z0-9_$.])` + h + q + regexp.QuoteMeta(name) + q + `\s*[,)]`)
			if re.MatchString(line) {
				return true
			}
		}
	}
	return false
}

// readInside reads a relative path when, with every link resolved, it is a regular .ts file
// inside the directory the command runs in. A pipe or a device in place at the path is refused
// by the check before the open; the open does not block either, so one swapped in between the
// check and the open is never waited on; and it checks that the file it opened is the one it
// checked.
func readInside(path string) ([]byte, bool) {
	wd, err := os.Getwd()
	if err != nil {
		return nil, false
	}
	root, err := filepath.EvalSymlinks(wd)
	if err != nil {
		return nil, false
	}
	real, err := filepath.EvalSymlinks(filepath.Join(wd, path))
	if err != nil || !strings.HasSuffix(real, ".ts") {
		return nil, false
	}
	rel, err := filepath.Rel(root, real)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return nil, false
	}
	before, err := os.Lstat(real)
	if err != nil || !before.Mode().IsRegular() {
		return nil, false
	}
	f, err := os.OpenFile(real, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, false
	}
	defer f.Close()
	after, err := f.Stat()
	if err != nil || !after.Mode().IsRegular() || !os.SameFile(before, after) {
		return nil, false
	}
	b, err := io.ReadAll(io.LimitReader(f, maxDeclaredFile+1))
	if err != nil || len(b) > maxDeclaredFile {
		return nil, false
	}
	return b, true
}
