// probe runs small Go programs in yaegi, with no stdlib symbols, and prints
// what each returns or the error. Each case is one question about what the
// interpreter supports.
package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/traefik/yaegi/interp"
)

type tcase struct{ name, src, expr string }

var cases = []tcase{
	{"builtin max (Go 1.21)", `package main
var X = max(2, 3)`, "main.X"},
	{"builtin min (Go 1.21)", `package main
var X = min(2, 3)`, "main.X"},
	{"builtin clear (Go 1.21)", `package main
var m = map[string]int{"a": 1}
func f() int { clear(m); return len(m) }`, "main.f()"},
	{"range over int (Go 1.22)", `package main
func f() int { n := 0; for i := range 3 { n += i }; return n }`, "main.f()"},
	{"range over func (Go 1.23)", `package main
func seq(yield func(int) bool) { for i := 0; i < 3; i++ { if !yield(i) { return } } }
func f() int { n := 0; for i := range seq { n += i }; return n }`, "main.f()"},
	{"type switch on struct in interface", `package main
type I interface{ isI() }
type S string
type K struct{ k string }
func (S) isI() {}
func (K) isI() {}
func which(v I) string { switch v := v.(type) { case S: return "S " + string(v); case K: return "K " + v.k }; return "none" }
func f() string { return which(S("a")) + ", " + which(K{"b"}) }`, "main.f()"},
	{"type switch through map of interface", `package main
type I interface{ isI() }
type S string
type K struct{ k string }
func (S) isI() {}
func (K) isI() {}
func which(v any) string { switch v := v.(type) { case S: return "S " + string(v); case K: return "K " + v.k }; return "none" }
func f() string { m := map[string]I{"a": S("a"), "b": K{"b"}}; return which(m["a"]) + ", " + which(m["b"]) }`, "main.f()"},
	{"type switch on I (not any)", `package main
type I interface{ isI() }
type S string
type K struct{ k string }
func (S) isI() {}
func (K) isI() {}
func which(v I) string { switch v := v.(type) { case S: return "S " + string(v); case K: return "K " + v.k }; return "none" }
func f() string { m := map[string]I{"a": S("a"), "b": K{"b"}}; return which(m["a"]) + ", " + which(m["b"]) }`, "main.f()"},
	{"generic function", `package main
func Max[T int | float64](a, b T) T { if a > b { return a }; return b }
var X = Max(2, 3)`, "main.X"},
	{"generic type Opt[T]", `package main
type Opt[T any] struct{ v T; set bool }
func Some[T any](v T) Opt[T] { return Opt[T]{v, true} }
type F struct{ Replicas Opt[int] }
var X = F{Replicas: Some(3)}.Replicas.v`, "main.X"},
	{"generic type Opt[T], read through a variable", `package main
type Opt[T any] struct{ v T; set bool }
func Some[T any](v T) Opt[T] { return Opt[T]{v, true} }
func f() int { o := Some(3); return o.v }`, "main.f()"},
	{"generic type Opt[T], literal without a function", `package main
type Opt[T any] struct{ V T; Set bool }
type F struct{ Replicas Opt[int] }
func f() int { x := F{Replicas: Opt[int]{V: 3, Set: true}}; return x.Replicas.V }`, "main.f()"},
	{"generic function, any constraint", `package main
func Id[T any](a T) T { return a }
var X = Id(3)`, "main.X"},
	{"generic function, cmp.Ordered-like constraint", `package main
type Ordered interface{ ~int | ~float64 | ~string }
func Max[T Ordered](a, b T) T { if a > b { return a }; return b }
func f() int { return Max(2, 3) }`, "main.f()"},
	{"type switch on any holding a string type", `package main
type S string
func which(v any) string { switch v.(type) { case S: return "S"; case string: return "string" }; return "none" }
func f() string { var i any = S("a"); return which(i) }`, "main.f()"},
	{"generic with constraint interface and method", `package main
type Kind interface{ ~string }
type Ref[K Kind] struct{ name string }
func (r Ref[K]) Name() string { return r.name }
var X = Ref[string]{"a"}.Name()`, "main.X"},
	{"struct embedding with promoted fields", `package main
type Base struct{ Priority string; Memory int }
type Web struct{ Base; Image string }
var X = Web{Base: Base{Priority: "standard"}, Image: "i"}.Priority`, "main.X"},
	{"embedding with promoted method", `package main
type Base struct{ n int }
func (b Base) N() int { return b.n }
type Web struct{ Base }
type Ner interface{ N() int }
func f() int { var x Ner = Web{Base{7}}; return x.N() }`, "main.f()"},
	{"method value and closure", `package main
type W struct{ n int }
func (w *W) Inc() { w.n++ }
func f() int { w := &W{}; g := w.Inc; g(); g(); return w.n }`, "main.f()"},
	{"package var init order (dependency, not text)", `package main
var A = B + 1
var B = 2`, "main.A"},
	{"panic message", `package main
func f() int { panic("boom") }`, "main.f()"},
	{"import os with no symbols exposed", `package main
import "os"
var X = os.Getenv("HOME")`, "main.X"},
	{"import unsafe with no symbols exposed", `package main
import "unsafe"
var X = unsafe.Sizeof(1)`, "main.X"},
	{"import reflect with no symbols exposed", `package main
import "reflect"
var X = reflect.TypeOf(1).String()`, "main.X"},
	{"goroutine and channel, no imports", `package main
func f() int { c := make(chan int); go func() { c <- 42 }(); return <-c }`, "main.f()"},
	{"goroutine that outlives the evaluation", `package main
var n int
func f() int { go func() { for { n++ } }(); return 1 }`, "main.f()"},
}

func main() {
	for _, c := range cases {
		i := interp.New(interp.Options{Env: []string{}})
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		_, err := i.EvalWithContext(ctx, c.src)
		var v any
		if err == nil {
			var rv interface{ Interface() any }
			r, e := i.EvalWithContext(ctx, c.expr)
			err = e
			if e == nil && r.IsValid() {
				rv = r
				v = rv.Interface()
			}
		}
		cancel()
		if err != nil {
			fmt.Fprintf(os.Stdout, "%-48s ERROR %v\n", c.name, err)
		} else {
			fmt.Fprintf(os.Stdout, "%-48s ok    %v\n", c.name, v)
		}
	}
}
