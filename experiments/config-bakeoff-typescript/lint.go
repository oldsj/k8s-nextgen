package main

// lint.go: a SKETCH of enforcing a restricted subset ("declarations only").
//
// It parses the script esbuild produced with goja's parser, walks the syntax
// tree by reflection, and reports loops, branches, functions, classes and
// reassignment. It is here to find out how much work the idea is, not to be
// a linter: see the write-up for what it cannot see.

import (
	"fmt"
	"reflect"
	"sort"
	"strings"

	"github.com/dop251/goja/ast"
	"github.com/dop251/goja/parser"
	"github.com/dop251/goja/token"
)

// notAllowed maps a syntax-tree node type to what the user is told.
var notAllowed = map[string]string{
	"ForStatement":         "a for loop",
	"ForInStatement":       "a for-in loop",
	"ForOfStatement":       "a for-of loop",
	"WhileStatement":       "a while loop",
	"DoWhileStatement":     "a do-while loop",
	"IfStatement":          "an if statement",
	"SwitchStatement":      "a switch statement",
	"FunctionLiteral":      "a function",
	"ArrowFunctionLiteral": "an arrow function",
	"ClassLiteral":         "a class",
	"AssignExpression":     "an assignment to something that already exists",
	"TryStatement":         "a try statement",
	"ThrowStatement":       "a throw statement",
}

func lint(js string) ([]string, error) {
	prog, err := parser.ParseFile(nil, "config.js", js, 0)
	if err != nil {
		return nil, err
	}

	// esbuild wraps the bundle in (() => { ... })(); look inside the wrapper.
	var root any = prog.Body
	if len(prog.Body) == 1 {
		if stmt, ok := prog.Body[0].(*ast.ExpressionStatement); ok {
			if call, ok := stmt.Expression.(*ast.CallExpression); ok {
				if wrapper, ok := call.Callee.(*ast.ArrowFunctionLiteral); ok {
					root = wrapper.Body
				}
			}
		}
	}

	seen := map[string]bool{}
	report := func(n ast.Node, what string) {
		pos := prog.File.Position(int(n.Idx0()) - prog.File.Base())
		if !strings.HasSuffix(pos.Filename, ".ts") {
			return // code esbuild added, not code the user wrote
		}
		seen[fmt.Sprintf("%s:%d:%d: %s is not allowed in a declarations-only configuration", pos.Filename, pos.Line, pos.Column, what)] = true
	}

	var walk func(v reflect.Value)
	walk = func(v reflect.Value) {
		switch v.Kind() {
		case reflect.Interface, reflect.Pointer:
			if v.IsNil() {
				return
			}
			if v.Kind() == reflect.Pointer && v.Elem().Kind() == reflect.Struct {
				if node, ok := v.Interface().(ast.Node); ok {
					name := v.Elem().Type().Name()
					if what, bad := notAllowed[name]; bad {
						report(node, what)
					}
					// x++ and x-- are reassignment too.
					if u, ok := node.(*ast.UnaryExpression); ok && (u.Operator == token.INCREMENT || u.Operator == token.DECREMENT) {
						report(node, "an assignment to something that already exists")
					}
				}
			}
			walk(v.Elem())
		case reflect.Struct:
			for i := 0; i < v.NumField(); i++ {
				if v.Type().Field(i).IsExported() {
					walk(v.Field(i))
				}
			}
		case reflect.Slice:
			for i := 0; i < v.Len(); i++ {
				walk(v.Index(i))
			}
		}
	}
	walk(reflect.ValueOf(root))

	findings := make([]string, 0, len(seen))
	for f := range seen {
		findings = append(findings, f)
	}
	sort.Strings(findings)
	return findings, nil
}
