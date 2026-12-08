package main

// stage2Attacks holds the attacks of the stage 2 pass (verify/REPORT-stage2.md). Each file of
// that pass adds its own in an init function, so files can be added without editing main.
var stage2Attacks = map[string]func() bool{}
