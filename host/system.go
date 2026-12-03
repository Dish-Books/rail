package main

import (
	"context"
	"fmt"
	"io"
	"os/exec"
	"strings"
)

type Cmd struct {
	Argv  []string
	Stdin io.Reader
}

type System interface {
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

func tail(out []byte) string {
	s := strings.TrimSpace(string(out))
	if len(s) > 400 {
		s = "…" + s[len(s)-400:]
	}
	return s
}
