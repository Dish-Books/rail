package main

import (
	"context"
	"fmt"
	"io"
	"os/exec"
	"strings"
)

// Cmd is a command rail-host runs: macOS's own tools, and everything run as a
// sandbox user (see asUser).
type Cmd struct {
	Argv  []string
	Stdin io.Reader
}

// System is how rail-host touches the machine beyond its own files, so the
// tests can stand in for macOS.
type System interface {
	// Run runs c to its end and returns its output, stdout and stderr
	// together; the error carries the output's tail when it exits non-zero.
	Run(ctx context.Context, c Cmd) ([]byte, error)
}

type realSystem struct{}

func (realSystem) Run(ctx context.Context, c Cmd) ([]byte, error) {
	cmd := exec.CommandContext(ctx, c.Argv[0], c.Argv[1:]...)
	cmd.Stdin = c.Stdin
	out, err := cmd.CombinedOutput()
	if err != nil {
		return out, fmt.Errorf("%s: %w: %s", c.Argv[0], err, tail(out))
	}
	return out, nil
}

// tail is the end of a command's output, for an error.
func tail(out []byte) string {
	s := strings.TrimSpace(string(out))
	if len(s) > 400 {
		s = "…" + s[len(s)-400:]
	}
	return s
}
