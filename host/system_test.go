package main

import (
	"context"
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

func TestTail(t *testing.T) {
	long := strings.Repeat("a", 500) + "end"
	if got := tail([]byte(long)); len(got) != 400+len("…") || !strings.HasSuffix(got, "end") {
		t.Fatal(got)
	}
	if tail([]byte("  short \n")) != "short" {
		t.Fatal(tail([]byte("short")))
	}
}
