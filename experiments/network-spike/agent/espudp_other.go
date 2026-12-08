//go:build !linux

package main

func cmdESPUDP(args []string) { panic("linux only") }
