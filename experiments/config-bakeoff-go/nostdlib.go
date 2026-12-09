//go:build !stdlib

package main

import (
	"errors"

	"github.com/traefik/yaegi/interp"
)

// The default build does not link yaegi's standard library symbols at all.
func useStdlib(*interp.Interpreter) error {
	return errors.New("-stdlib needs a build with -tags stdlib")
}
