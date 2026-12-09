package main

// check.go: type-checking a configuration inside the binary, with go/types
// from Go's standard library. No Go toolchain, no gopls. It reads the same
// in-memory tree the evaluator runs, before positions are added, with the
// kinds package generated fresh.

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"go/types"
	"io/fs"
	"path"
	"sort"
	"strings"
	"testing/fstest"
)

type treeImporter struct {
	fset *token.FileSet
	mfs  fstest.MapFS
	done map[string]*types.Package
	errs *[]string
}

func (t *treeImporter) Import(importPath string) (*types.Package, error) {
	if p, ok := t.done[importPath]; ok {
		return p, nil
	}
	if importPath != module && !strings.HasPrefix(importPath, module+"/") {
		return nil, fmt.Errorf("%q is not available to a configuration: only packages under %s/ can be imported", importPath, module)
	}
	dir := gopath + "/src/" + importPath
	entries, err := fs.ReadDir(t.mfs, dir)
	if err != nil {
		return nil, fmt.Errorf("no package %q", importPath)
	}
	var files []*ast.File
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".go") {
			continue
		}
		name := path.Join(dir, e.Name())
		src, _ := fs.ReadFile(t.mfs, name)
		f, err := parser.ParseFile(t.fset, strings.TrimPrefix(name, prefix), src, parser.SkipObjectResolution)
		if err != nil {
			*t.errs = append(*t.errs, err.Error())
			continue
		}
		files = append(files, f)
	}
	conf := types.Config{
		Importer: t,
		Error:    func(err error) { *t.errs = append(*t.errs, err.Error()) },
	}
	p, _ := conf.Check(importPath, t.fset, files, nil)
	t.done[importPath] = p
	return p, nil
}

// typeCheck returns the type errors of the package at importPath and of
// everything it imports, sorted and without duplicates.
func typeCheck(root, importPath string, s *Schema) ([]string, error) {
	mfs, err := loadTreeRaw(root, s)
	if err != nil {
		return nil, err
	}
	var errs []string
	t := &treeImporter{fset: token.NewFileSet(), mfs: mfs, done: map[string]*types.Package{}, errs: &errs}
	if _, err := t.Import(importPath); err != nil {
		return nil, err
	}
	sort.Strings(errs)
	out := errs[:0]
	for i, e := range errs {
		if i == 0 || e != errs[i-1] {
			out = append(out, e)
		}
	}
	return out, nil
}
