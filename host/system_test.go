package main

import (
	"bytes"
	"context"
	"os"
	"strings"
	"testing"
)

func TestRealSystemRun(t *testing.T) {
	var s realSystem
	out, err := s.Run(context.Background(), Cmd{Argv: []string{"sh", "-c", "cat; echo out"}, Stdin: strings.NewReader("in ")})
	if err != nil || string(out) != "in out\n" {
		t.Fatalf("%q %v", out, err)
	}
	_, err = s.Run(context.Background(), Cmd{Argv: []string{"sh", "-c", "echo broke; exit 3"}})
	if err == nil || !strings.Contains(err.Error(), "exit status 3: broke") {
		t.Fatal(err)
	}
}

func TestRealSystemStart(t *testing.T) {
	var s realSystem
	var out bytes.Buffer
	p, err := s.Start(Cmd{Argv: []string{"sh", "-c", "echo started"}, Stdout: &out})
	if err != nil {
		t.Fatal(err)
	}
	if !s.Alive(p.Pid()) {
		t.Fatal("not alive before Wait reaped it")
	}
	if err := p.Wait(); err != nil || out.String() != "started\n" {
		t.Fatal(err, out.String())
	}
	if s.Alive(p.Pid()) {
		t.Fatal("alive after it exited")
	}
	if _, err := s.Start(Cmd{Argv: []string{"/nonexistent/binary"}}); err == nil {
		t.Fatal("started a binary that isn't there")
	}
	// A process of another user's answers kill(0) with EPERM.
	if os.Getuid() != 0 && !s.Alive(1) {
		t.Fatal("pid 1 isn't alive")
	}
}

func TestTail(t *testing.T) {
	long := strings.Repeat("a", 500) + "end"
	if got := tail([]byte(long)); len(got) != 400+len("…") || !strings.HasSuffix(got, "end") {
		t.Fatal(got)
	}
	if tail([]byte("  short \n")) != "short" {
		t.Fatal(tail([]byte("short")))
	}
}
