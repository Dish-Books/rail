package main

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func runnerHost(t *testing.T) (*testEnv, *fakeRail) {
	rail := newFakeRail(t, false)
	rail.runner = func(w http.ResponseWriter, r *http.Request) {
		sum := "\"" + fileSumOf("runner v2") + "\""
		if r.Header.Get("If-None-Match") == sum {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", sum)
		io.WriteString(w, "runner v2")
	}
	env := newTestHost(t, func(c *Config) { c.URL = rail.url() })
	return env, rail
}

func fileSumOf(s string) string {
	path := filepath.Join(os.TempDir(), "rail-host-sum")
	os.WriteFile(path, []byte(s), 0o600)
	defer os.Remove(path)
	return fileSum(path)
}

func TestFetchRunner(t *testing.T) {
	env, rail := runnerHost(t)
	ctx := context.Background()
	path, err := env.h.runner(ctx)
	if err != nil || path != env.h.dir("bin", "rail-runner") {
		t.Fatal(path, err)
	}
	data, _ := os.ReadFile(path)
	st, _ := os.Stat(path)
	if string(data) != "runner v2" || st.Mode().Perm() != 0o755 {
		t.Fatal(string(data), st.Mode())
	}
	if rail.lastHeader().Get("X-Rail-Host-Token") != "host-token" {
		t.Fatal(rail.lastHeader())
	}
	// The same one again: Rail says so, and nothing is written.
	if _, err := env.h.runner(ctx); err != nil || rail.lastHeader().Get("If-None-Match") == "" {
		t.Fatal(err)
	}

	// Rail fails: the one there is kept.
	rail.runner = func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusInternalServerError) }
	if p, err := env.h.runner(ctx); err != nil || p != path || !strings.Contains(env.log.String(), "keeping the runner") {
		t.Fatal(p, err)
	}
	// None there, and Rail has none.
	os.Remove(path)
	if _, err := env.h.runner(ctx); err == nil || !strings.Contains(err.Error(), "500") {
		t.Fatal(err)
	}
}

func TestFetchRunnerFails(t *testing.T) {
	env, rail := runnerHost(t)
	ctx := context.Background()
	// A body cut short.
	rail.runner = func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Length", "100")
		io.WriteString(w, "short")
		w.(http.Flusher).Flush()
		panic(http.ErrAbortHandler)
	}
	if _, err := env.h.runner(ctx); err == nil {
		t.Fatal("kept half a runner")
	}
	if _, err := os.Stat(env.h.dir("bin", "rail-runner.new")); !os.IsNotExist(err) {
		t.Fatal("left the partial file")
	}
	// Its folder can't be written.
	env, _ = runnerHost(t)
	os.Chmod(env.h.dir("bin"), 0o500)
	if _, err := env.h.runner(ctx); err == nil {
		t.Fatal("wrote where it couldn't")
	}
	// Rail isn't there.
	env = newTestHost(t, nil)
	if _, err := env.h.runner(ctx); err == nil {
		t.Fatal("fetched from nowhere")
	}
}

func TestFileSum(t *testing.T) {
	dir := t.TempDir()
	if fileSum(filepath.Join(dir, "none")) != "" || fileSum(dir) != "" {
		t.Fatal("summed what isn't a file")
	}
}
