package main

import (
	"bytes"
	"context"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRunFlags(t *testing.T) {
	var out, errs bytes.Buffer
	if code := run(context.Background(), []string{"-version"}, &out, &errs, newFakeSys()); code != 0 || out.String() != "dev\n" {
		t.Fatal(code, out.String())
	}
	if code := run(context.Background(), []string{"-nope"}, &out, &errs, newFakeSys()); code != 2 {
		t.Fatal(code)
	}
	errs.Reset()
	missing := filepath.Join(t.TempDir(), "none.json")
	if code := run(context.Background(), []string{"-config", missing}, &out, &errs, newFakeSys()); code != 1 ||
		!strings.Contains(errs.String(), "none.json") {
		t.Fatal(code, errs.String())
	}
}

func TestRunCheckAndServe(t *testing.T) {
	env := newTestHost(t, nil)
	var out, errs bytes.Buffer
	if code := run(context.Background(), []string{"-config", env.cfg, "-check"}, &out, &errs, env.sys); code != 0 ||
		strings.Contains(out.String(), "host-token") || !strings.Contains(out.String(), "url ws://") {
		t.Fatal(code, out.String())
	}

	// It serves until its context ends; Rail isn't there, so it keeps trying.
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if code := run(ctx, []string{"-config", env.cfg}, &out, &errs, env.sys); code != 0 {
		t.Fatal(code, errs.String())
	}

	// A state folder it can't set up.
	writeConfig(t, env.cfg, map[string]any{"url": "ws://127.0.0.1:1/sandbox/socket", "host_token": "t", "state_dir": "/"})
	errs.Reset()
	if code := run(context.Background(), []string{"-config", env.cfg}, &out, &errs, env.sys); code != 1 {
		t.Fatal(code, errs.String())
	}
}
