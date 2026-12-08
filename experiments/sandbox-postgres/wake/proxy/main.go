// wake-proxy: listens on -listen; while the backend is asleep, the first accepted
// connection runs -restore once, then every waiting connection dials the backend
// every 10 ms until it connects, then splices both ways.
package main

import (
	"flag"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"sync"
	"time"
)

func main() {
	listen := flag.String("listen", "127.0.0.1:6432", "")
	backend := flag.String("backend", "10.77.1.2:5432", "")
	restore := flag.String("restore", "/work/restore.sh", "")
	flag.Parse()
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	var mu sync.Mutex
	var waking chan struct{} // non-nil while a restore runs or has run in this cycle
	for {
		c, err := ln.Accept()
		if err != nil {
			log.Fatal(err)
		}
		go func(c net.Conn) {
			defer c.Close()
			b, err := net.DialTimeout("tcp", *backend, 50*time.Millisecond)
			if err != nil { // asleep: start (or join) one restore
				mu.Lock()
				if _, statErr := os.Stat("/work/asleep"); statErr == nil && waking == nil {
					waking = make(chan struct{})
					ch := waking
					go func() {
						t := time.Now()
						out, err := exec.Command(*restore).CombinedOutput()
						log.Printf("restore took %v err=%v %s", time.Since(t), err, out)
						mu.Lock()
						waking = nil
						mu.Unlock()
						close(ch)
					}()
				}
				mu.Unlock()
				deadline := time.Now().Add(30 * time.Second)
				for time.Now().Before(deadline) {
					b, err = net.DialTimeout("tcp", *backend, 100*time.Millisecond)
					if err == nil {
						break
					}
					time.Sleep(10 * time.Millisecond)
				}
				if err != nil {
					log.Printf("backend never came up: %v", err)
					return
				}
			}
			defer b.Close()
			go func() { io.Copy(b, c); b.(*net.TCPConn).CloseWrite() }()
			io.Copy(c, b)
		}(c)
	}
}
