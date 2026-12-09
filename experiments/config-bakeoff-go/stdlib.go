//go:build stdlib

package main

// stdlib.go: only used with -stdlib, to show what the default build leaves out.

import (
	"github.com/traefik/yaegi/interp"
	"github.com/traefik/yaegi/stdlib"
)

func useStdlib(i *interp.Interpreter) error { return i.Use(stdlib.Symbols) }
