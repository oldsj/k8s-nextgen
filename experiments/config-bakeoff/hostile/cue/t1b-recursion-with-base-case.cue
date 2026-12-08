// Recursion that would end: Fibonacci written as a self-referring definition.
#Fib: {
	n: int
	if n < 2 {out: n}
	if n >= 2 {out: (#Fib & {"n": n - 1}).out + (#Fib & {"n": n - 2}).out}
}
x: (#Fib & {n: 25}).out
