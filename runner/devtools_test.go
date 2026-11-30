package main

import (
	"io"
	"net"
	"testing"
)

func TestDevtoolsChannelBridgesToTheSandboxsBrowser(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		_, _ = io.Copy(c, c) // an echo stands in for Chrome
	}()

	r := newFakeRail(t)
	startDaemon(t, r, "")
	fc := r.next(t)
	port := ln.Addr().(*net.TCPAddr).Port

	fc.send(msg{"t": "open", "ch": 1, "kind": "devtools", "port": port})
	fc.sendFrame(1, 0, 0, []byte("GET /json/version"))

	var got []byte
	for len(got) < len("GET /json/version") {
		e := fc.next(t)
		if e.frame != nil && e.frame.ch == 1 {
			got = append(got, e.frame.data...)
			fc.send(msg{"t": "ack", "ch": 1, "stream": 0, "offset": len(got)})
		}
		if e.msg != nil && e.msg.str("t") == "close" {
			t.Fatalf("closed: %v", e.msg)
		}
	}
	if string(got) != "GET /json/version" {
		t.Fatalf("echo %q", got)
	}

	// Rail closing the channel closes the connection to the browser.
	fc.send(msg{"t": "close", "ch": 1})
}

func TestDevtoolsChannelToNoBrowserIsClosedSayingSo(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()

	r := newFakeRail(t)
	startDaemon(t, r, "")
	fc := r.next(t)
	fc.send(msg{"t": "open", "ch": 3, "kind": "devtools", "port": port})
	m := fc.waitMsg(t, "close")
	if m.num("ch") != 3 || m.str("error") == "" {
		t.Fatalf("close %v", m)
	}
}
