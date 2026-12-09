package main

// `nextgen debug oidc-echo` is the app behind a route in scripts/home-sign-in.sh: it answers
// every request with the request's own head, byte for byte as the gateway sent it, and the
// address it came from. It reads the socket itself, with no HTTP library, so no spelling of
// a header is folded or dropped before it is shown.
//
//   - A request with an Upgrade header gets 101 for whatever it asked, with a WebSocket
//     handshake's answer when it asked for one, then the request's head, and then its own bytes
//     back, until it closes.
//   - A path that starts /set-cookie gets Set-Cookie headers that try to take the gateway's
//     cookie names, and one harmless cookie.
//   - Each request is one line on standard output, so a script can count them.

import (
	"bufio"
	"bytes"
	"crypto/sha1"
	"encoding/base64"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"time"
)

const debugOIDCEchoUsage = "debug oidc-echo --listen HOST:PORT [--name N]"

func debugOIDCEcho(args []string) int {
	fs := flag.NewFlagSet("debug oidc-echo", flag.ContinueOnError)
	listen := fs.String("listen", "", "where to listen")
	name := fs.String("name", "app", "a name for this app, shown in every answer")
	if fs.Parse(args) != nil || fs.NArg() > 0 || *listen == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugOIDCEchoUsage)
		return exitError
	}
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug oidc-echo:", err)
		return exitError
	}
	var mu sync.Mutex
	say := func(format string, a ...any) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Printf(format+"\n", a...)
	}
	say("%s: listening on %s", *name, ln.Addr())
	for {
		c, err := ln.Accept()
		if err != nil {
			fmt.Fprintln(os.Stderr, "nextgen debug oidc-echo:", err)
			return exitError
		}
		go echoConn(c, *name, say)
	}
}

func echoConn(c net.Conn, name string, say func(string, ...any)) {
	defer c.Close()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	br := bufio.NewReaderSize(c, 128<<10)
	var head bytes.Buffer
	for head.Len() < 128<<10 {
		line, err := br.ReadBytes('\n')
		head.Write(line)
		if err != nil {
			return
		}
		if len(bytes.TrimRight(line, "\r\n")) == 0 {
			break
		}
	}
	first, _, _ := strings.Cut(head.String(), "\r\n")
	parts := strings.Fields(first)
	path := ""
	if len(parts) > 1 {
		path = parts[1]
	}
	upgrade, wsKey := "", ""
	for _, l := range strings.Split(head.String(), "\r\n")[1:] {
		if k, v, ok := strings.Cut(l, ":"); ok && strings.EqualFold(strings.TrimSpace(k), "upgrade") {
			upgrade = strings.TrimSpace(v)
		} else if ok && strings.EqualFold(strings.TrimSpace(k), "sec-websocket-key") {
			wsKey = strings.TrimSpace(v)
		}
	}
	say("%s: request %s", name, first)
	if upgrade != "" {
		// It switches to whatever it is asked for, as a careless app might. For a WebSocket it
		// gives the handshake's answer (RFC 6455); it then echoes bytes and parses no frames.
		_ = c.SetReadDeadline(time.Time{})
		start := time.Now()
		accept := ""
		if strings.EqualFold(upgrade, "websocket") && !strings.HasPrefix(path, "/ws-no-accept") {
			sum := sha1.Sum([]byte(wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
			accept = "Sec-WebSocket-Accept: " + base64.StdEncoding.EncodeToString(sum[:]) + "\r\n"
		}
		fmt.Fprintf(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: %s\r\nConnection: Upgrade\r\n%s\r\n", upgrade, accept)
		_, _ = c.Write(head.Bytes()) // first the handshake as it arrived, so a script sees its headers
		_, _ = io.Copy(c, br)
		say("%s: upgrade closed after %.1f s", name, time.Since(start).Seconds())
		return
	}
	body := fmt.Sprintf("app: %s\nremote: %s\n%s", name, c.RemoteAddr(), head.String())
	extra := ""
	if strings.HasPrefix(path, "/set-cookie") {
		extra = "Set-Cookie: __Host-nextgen-sign-in=planted; Path=/; Secure\r\n" +
			"Set-Cookie: __host-NEXTGEN-sign-in-start=planted; Path=/; Secure\r\n" +
			"Set-Cookie:  __Host-nextgen-sign-in =planted; Domain=example.test\r\n" +
			"Set-Cookie: app=kept; Path=/\r\n"
	}
	fmt.Fprintf(c, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n%s\r\n%s", len(body), extra, body)
}

// The debug commands of the sign-in slice join the debug mode here, so this slice changes no
// other file's switch. (The one-line alternative is a case in runDebug, in debug.go.)
func init() {
	prev := modes["debug"]
	modes["debug"] = mode{prev.usage + " | " + debugOIDCEchoUsage + " | " + debugOIDCProviderUsage, func(args []string) int {
		if len(args) > 0 {
			switch args[0] {
			case "oidc-echo":
				return debugOIDCEcho(args[1:])
			case "oidc-provider":
				return debugOIDCProvider(args[1:])
			}
		}
		return prev.run(args)
	}}
}
