package h

func deeper(n int) int { return deeper(n+1) + 1 }

var X = deeper(0)
