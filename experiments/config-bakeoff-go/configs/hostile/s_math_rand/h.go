package h

import (
	"math/rand"
	"strconv"
)

func init() { panic("a random number: " + strconv.Itoa(rand.Intn(1000))) }
