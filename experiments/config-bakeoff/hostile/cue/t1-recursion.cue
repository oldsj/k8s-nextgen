// Unbounded recursion: a definition that refers to itself with no base case.
#Count: {
	n:    int
	next: (#Count & {n: n + 1}).next
}
x: (#Count & {n: 0}).next
