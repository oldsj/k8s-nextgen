// Package authoring evaluates a TypeScript source file into the objects it declares, on a
// person's machine, for the command-line tool (plans/stage5.md). It joins the entry file and
// its imports into one script with the types stripped (esbuild), runs it sealed (goja), and
// returns each declared object with the position of the call that declared it, or refusals.
//
// It judges three things and no more: whether the file evaluates, whether an object is
// declared twice, and whether a reference is written as a handle or ref() of the right kind.
// Every other check is the server's, on the changeset. It imports internal/kinds for its types
// only, and nothing of the store, admission or the API; only this package imports the two
// libraries.
package authoring

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/evanw/esbuild/pkg/api"
)

// importRefused is the error the sealed-imports plugin returns; esbuild hands it back as the
// message's Detail, with the import's position.
type importRefused struct{ imp, why string }

func (e *importRefused) Error() string { return fmt.Sprintf("%q: %s", e.imp, e.why) }

// script is the entry file and its imports joined into one script, with an inline source map
// whose paths are relative to root.
type script struct {
	js    string
	root  string // the entry file's folder, absolute: imports may not leave it
	real  string // root with every link resolved: no imported file's real path may leave it
	typed string // the entry file's folder as typed on the command line
}

// bundle joins the entry file and every file it imports into one script with the types
// stripped. A file imports only .ts and .json files inside the entry file's folder, by relative
// path: there are no packages and no host modules. Warnings refuse as errors do: esbuild warns
// about what is always a mistake in a source file, such as a key written twice in one object.
func bundle(entry string) (script, []Refusal) {
	abs, err := filepath.Abs(entry)
	if err != nil {
		return script{}, []Refusal{refuse("T0101", map[string]string{"problem": err.Error()}, Position{File: entry})}
	}
	sc := script{root: filepath.Dir(abs), typed: filepath.Dir(entry)}
	if sc.real, err = filepath.EvalSymlinks(sc.root); err != nil {
		return sc, []Refusal{refuse("T0101", map[string]string{"problem": entry + " cannot be read: " + err.Error()}, Position{File: entry})}
	}
	// The bundler names every file by its real path, so the folder is its real path from here on:
	// a folder reached through a link imports its own files as any other does. Positions still
	// print as the file was typed.
	sc.root = sc.real
	abs = filepath.Join(sc.real, filepath.Base(abs))
	if st, err := os.Stat(abs); err != nil || !st.Mode().IsRegular() {
		why := "it is not a regular file"
		if err != nil {
			why = err.Error()
		}
		if errors.Is(err, os.ErrNotExist) {
			why = "no such file"
		}
		return sc, []Refusal{refuse("T0101", map[string]string{"problem": entry + " cannot be read: " + why}, Position{File: entry})}
	}
	seal := api.Plugin{
		Name: "sealed-imports",
		Setup: func(b api.PluginBuild) {
			b.OnResolve(api.OnResolveOptions{Filter: `.*`}, func(a api.OnResolveArgs) (api.OnResolveResult, error) {
				if a.Kind == api.ResolveEntryPoint {
					return api.OnResolveResult{}, nil
				}
				p, err := sc.resolve(a.Path, a.ResolveDir)
				if err != nil {
					return api.OnResolveResult{}, err
				}
				if err := attributes(a.Path, p, a.With); err != nil {
					return api.OnResolveResult{}, err
				}
				return api.OnResolveResult{Path: p}, nil
			})
			// Every file, the entry file too, is read here, so the loader is the tool's choice:
			// TypeScript or JSON, never text or bytes, whatever an import attribute asks.
			b.OnLoad(api.OnLoadOptions{Filter: `.*`, Namespace: "file"}, func(a api.OnLoadArgs) (api.OnLoadResult, error) {
				return sc.load(a.Path, a.With)
			})
		},
	}
	result := api.Build(api.BuildOptions{
		EntryPoints:    []string{abs},
		AbsWorkingDir:  sc.root,
		Outfile:        filepath.Join(sc.root, "source.js"), // never written; it anchors the source map's paths
		Write:          false,
		Bundle:         true,
		Format:         api.FormatIIFE,
		Platform:       api.PlatformNeutral, // no built-in modules
		Target:         api.ES2020,
		Sourcemap:      api.SourceMapInline, // so a position names the .ts line, not the script's
		SourcesContent: api.SourcesContentExclude,
		// A tsconfig.json on disk does not change the output. verbatimModuleSyntax keeps an
		// import whose names are not used: a file that is imported runs, always.
		TsconfigRaw: `{"compilerOptions":{"verbatimModuleSyntax":true}}`,
		LogLevel:    api.LogLevelSilent,
		Plugins:     []api.Plugin{seal},
	})
	var out []Refusal
	for _, m := range append(result.Errors, result.Warnings...) {
		out = append(out, sc.message(m))
	}
	if len(out) > 0 {
		return sc, out
	}
	if len(result.OutputFiles) == 0 {
		return sc, []Refusal{refuse("T0101", map[string]string{"problem": "it produced no script"}, Position{File: entry})}
	}
	sc.js = string(result.OutputFiles[0].Contents)
	return sc, nil
}

// resolve finds the file an import names, or refuses it.
func (sc script) resolve(imp, from string) (string, error) {
	if !strings.HasPrefix(imp, "./") && !strings.HasPrefix(imp, "../") {
		return "", &importRefused{imp, "a source file imports its own files by relative path, and nothing else"}
	}
	target := filepath.Join(from, imp)
	if rel, err := filepath.Rel(sc.root, target); err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", &importRefused{imp, "it is outside the entry file's folder"}
	}
	switch filepath.Ext(target) {
	case ".ts", ".json":
	case "":
		target += ".ts"
	default:
		return "", &importRefused{imp, "only .ts and .json files can be imported"}
	}
	st, err := os.Stat(target)
	if err != nil {
		return "", &importRefused{imp, "there is no file " + filepath.Base(target) + " there"}
	}
	if !st.Mode().IsRegular() {
		return "", &importRefused{imp, "it is not a regular file"}
	}
	// A link, to the file or to a folder on its path, may not lead out of the folder.
	real, err := filepath.EvalSymlinks(target)
	if err != nil || !inside(sc.real, real) {
		return "", &importRefused{imp, "it is a link to a file outside the entry file's folder"}
	}
	return target, nil
}

func inside(dir, path string) bool {
	rel, err := filepath.Rel(dir, path)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel)
}

// attributes refuses an import attribute other than { type: "json" } on a .json file. An
// attribute can ask the bundler to read a file as text or bytes, whatever it holds.
func attributes(imp, path string, with map[string]string) error {
	for k, v := range with {
		if k != "type" || v != "json" || filepath.Ext(path) != ".json" {
			return &importRefused{fmt.Sprintf("%s with { %s: %q }", imp, k, v), `the only import attribute is { type: "json" }, on a .json file`}
		}
	}
	return nil
}

// sourceMapComment is the marker of a comment that names a source map, in any form a bundler
// reads; lineStartMap is one that starts a line.
var (
	sourceMapComment = regexp.MustCompile(`[#@][ \t]*sourceMappingURL=`)
	lineStartMap     = regexp.MustCompile(`(?m)^([ \t]*(?://|/\*))[#@]([ \t]*sourceMappingURL=)`)
)

// load reads one file. A source file's own source-map comment is never followed: positions
// come only from the map the tool makes, and a named map is a file the bundler would read.
// A comment that starts a line is made a plain comment, "//#" becoming "// ", which keeps
// every offset. One anywhere else may be inside a string, which the tool does not change, so
// it is refused.
func (sc script) load(path string, with map[string]string) (api.OnLoadResult, error) {
	if err := attributes(filepath.Base(path), path, with); err != nil {
		return api.OnLoadResult{}, err
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return api.OnLoadResult{}, err
	}
	text := lineStartMap.ReplaceAllString(string(b), "$1 $2")
	if loc := sourceMapComment.FindStringIndex(text); loc != nil {
		start := strings.LastIndex(text[:loc[0]], "\n") + 1
		lt := text[start:]
		if i := strings.IndexByte(lt, '\n'); i >= 0 {
			lt = lt[:i]
		}
		return api.OnLoadResult{Errors: []api.Message{{
			Text:     "a source-map comment (sourceMappingURL) that does not start a line; the tool follows no source map but its own, and changes no string",
			Location: &api.Location{File: path, Line: strings.Count(text[:loc[0]], "\n") + 1, Column: loc[0] - start, LineText: lt},
		}}}, nil
	}
	loader := api.LoaderTS
	if filepath.Ext(path) == ".json" {
		loader = api.LoaderJSON
	}
	return api.OnLoadResult{Contents: &text, Loader: loader, ResolveDir: filepath.Dir(path)}, nil
}

// position turns esbuild's location (a path relative to root, a 1-based line, a 0-based
// column) into the file as typed.
func (sc script) position(l *api.Location) Position {
	if l == nil {
		return Position{}
	}
	return Position{File: sc.typedPath(l.File), Line: l.Line, Column: l.Column + 1}
}

// typedPath turns a path relative to the entry's folder into the entry's folder as typed,
// joined with it.
func (sc script) typedPath(rel string) string {
	if filepath.IsAbs(rel) {
		if r, err := filepath.Rel(sc.root, rel); err == nil {
			rel = r
		}
	}
	return filepath.Join(sc.typed, rel)
}

func (sc script) message(m api.Message) Refusal {
	at := sc.position(m.Location)
	var ir *importRefused
	if e, ok := m.Detail.(error); ok && errors.As(e, &ir) {
		return refuse("T0102", map[string]string{"import": fmt.Sprintf("%q", ir.imp), "why": ir.why}, at)
	}
	text := m.Text
	if strings.HasPrefix(m.ID, "unsupported-dynamic-import") || strings.Contains(text, "import(") {
		return refuse("T0102", map[string]string{"import": "with import()", "why": "an import is a static import of a file by relative path"}, at)
	}
	if strings.HasPrefix(text, "Could not resolve") {
		return refuse("T0102", map[string]string{"import": strings.TrimPrefix(text, "Could not resolve "), "why": "no such file"}, at)
	}
	return refuse("T0101", map[string]string{"problem": text}, at)
}
