package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"strings"
	"syscall"
)

// Cmd is a command rail-host runs: macOS's own tools, and everything run as a
// sandbox user (see asUser).
type Cmd struct {
	Argv  []string
	Stdin io.Reader
	// Start only: where its output goes. Run returns it instead.
	Stdout io.Writer
}

// Proc is a command Start started.
type Proc interface {
	Pid() int
	Wait() error
}

// System is how rail-host touches the machine beyond its own files, so the
// tests can stand in for macOS.
type System interface {
	// Run runs c to its end and returns its output, stdout and stderr
	// together; the error carries the output's tail when it exits non-zero.
	Run(ctx context.Context, c Cmd) ([]byte, error)
	// Start starts c in a process group of its own, so it outlives rail-host.
	Start(c Cmd) (Proc, error)
	// Alive reports whether pid is a process, as one Start started before
	// rail-host restarted.
	Alive(pid int) bool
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

func (realSystem) Start(c Cmd) (Proc, error) {
	cmd := exec.Command(c.Argv[0], c.Argv[1:]...)
	cmd.Stdin = c.Stdin
	cmd.Stdout = c.Stdout
	cmd.Stderr = c.Stdout
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return execProc{cmd}, nil
}

func (realSystem) Alive(pid int) bool {
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

type execProc struct{ cmd *exec.Cmd }

func (p execProc) Pid() int    { return p.cmd.Process.Pid }
func (p execProc) Wait() error { return p.cmd.Wait() }

// tail is the end of a command's output, for an error.
func tail(out []byte) string {
	s := strings.TrimSpace(string(out))
	if len(s) > 400 {
		s = "…" + s[len(s)-400:]
	}
	return s
}
