package h

// One allocation of 1 GiB: a single native call the interpreter cannot interrupt.
var Big = make([]byte, 1<<30)
