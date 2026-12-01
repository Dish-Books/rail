package main

import (
	"context"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

const commit = "0123456789abcdef0123456789abcdef01234567"

func job() cacheJob {
	return cacheJob{Project: "prj_1", Commit: commit, Command: "bin/setup", Containers: []containerSpec{postgres()}}
}

// cacheHost is a host whose Rail serves an archive, and whose setup command
// leaves a home and a checkout as a real one would, with some things in them
// a cache must not keep.
func cacheHost(t *testing.T) (*testEnv, *fakeRail) {
	rail := newFakeRail(t, false)
	rail.archive = func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("project") != "prj_1" || r.URL.Query().Get("commit") != commit {
			http.NotFound(w, r)
			return
		}
		io.WriteString(w, "TAR")
	}
	env := newTestHost(t, func(c *Config) {
		c.URL = rail.url()
		withDocker(c)
	})
	me := os.Getuid()
	setVar(t, &owner, func(st fs.FileInfo) int {
		if strings.Contains(st.Name(), "foreign") || int(st.Sys().(*syscall.Stat_t).Uid) != me {
			return 0
		}
		return 700
	})
	env.sys.setHook(func(c Cmd, inner []string, dir string) ([]byte, error, bool) {
		if len(inner) < 3 || inner[0] != "/bin/sh" || inner[2] != "bin/setup" {
			return nil, nil, false
		}
		home := filepath.Dir(dir)
		for _, f := range []string{
			"Library/Caches/CocoaPods/pod.txt", ".gradle/caches/g.bin", "checkout/deps/dep/mix.exs",
			"checkout/_build/dev/app.beam", "Library/Caches/CocoaPods/foreign.txt", "checkout/deps/foreigndir/x",
			"elsewhere/secret",
		} {
			os.MkdirAll(filepath.Join(home, filepath.Dir(f)), 0o755)
			os.WriteFile(filepath.Join(home, f), []byte(f), 0o644)
		}
		os.Link(filepath.Join(home, "elsewhere/secret"), filepath.Join(home, ".gradle/caches/hardlink"))
		os.Symlink("../elsewhere", filepath.Join(home, ".gradle/caches/link"))
		syscall.Mkfifo(filepath.Join(home, ".gradle/caches/fifo"), 0o644)
		// A cache path through a symlink is skipped.
		os.Symlink(filepath.Join(home, "elsewhere"), filepath.Join(home, ".npm"))
		return []byte("setup ran\n"), nil, true
	})
	return env, rail
}

func TestBuildCache(t *testing.T) {
	env, rail := cacheHost(t)
	res, err := env.h.cache(context.Background(), job())
	if err != nil || res.(map[string]string)["state"] != "queued" {
		t.Fatal(res, err)
	}
	env.h.nextBuild(context.Background())
	env.h.bg.Wait()
	if !strings.Contains(env.log.String(), "cache is at "+commit) {
		t.Fatal(env.log.String())
	}
	if got := rail.lastHeader().Get("X-Rail-Host-Token"); got != "host-token" {
		t.Fatal(got)
	}
	cache := env.h.dir("caches", "prj_1", commit)
	for _, want := range []string{"home/Library/Caches/CocoaPods/pod.txt", "home/.gradle/caches/g.bin", "home/.gradle/caches/link",
		"checkout/deps/dep/mix.exs", "checkout/_build/dev/app.beam"} {
		if _, err := os.Lstat(filepath.Join(cache, want)); err != nil {
			t.Error(want, err)
		}
	}
	for _, gone := range []string{"home/Library/Caches/CocoaPods/foreign.txt", "checkout/deps/foreigndir", "home/.gradle/caches/hardlink",
		"home/.gradle/caches/fifo", "home/.npm", "home/elsewhere"} {
		if _, err := os.Lstat(filepath.Join(cache, gone)); err == nil {
			t.Error("kept", gone)
		}
	}
	log, _ := os.ReadFile(env.h.dir("logs", "cache-prj_1.log"))
	if !strings.Contains(string(log), "setup ran") || len(env.sys.ran("run -d --name rail-cache-prj_1-postgres")) != 1 ||
		len(env.sys.ran("volume ls -q --filter label=dev.railai.task-sandbox=cache-prj_1")) != 1 {
		t.Fatal(string(log))
	}
	// The build user is gone, and the cache is there for the next ask.
	if len(env.sys.ran("dscl . -delete /Users/rail700")) != 1 {
		t.Fatal("build user kept")
	}
	if res, _ := env.h.cache(context.Background(), job()); res.(map[string]string)["state"] != "cached" {
		t.Fatal(res)
	}

	// A sandbox of the project's starts with it.
	env.sys.setHook(nil)
	env.create(t, "sbx_1")
	u := env.h.st.Sandboxes["sbx_1"].User
	if _, err := os.Stat(filepath.Join(u.Home, "Library/Caches/CocoaPods/pod.txt")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(env.srv, "sbx_1", "repo", "deps/dep/mix.exs")); err != nil {
		t.Fatal(err)
	}
	if len(env.sys.ran("chown -R -h "+u.Name+":staff")) != 2 {
		t.Fatal(env.sys.calls)
	}

	// A newer commit replaces it.
	env, _ = cacheHost(t)
	os.MkdirAll(env.h.dir("caches", "prj_1", strings.Repeat("a", 40)), 0o700)
	env.h.cache(context.Background(), job())
	env.h.nextBuild(context.Background())
	env.h.bg.Wait()
	if env.h.cachedAt("prj_1") != commit {
		t.Fatal(env.h.cachedAt("prj_1"))
	}
	entries, _ := os.ReadDir(env.h.dir("caches", "prj_1"))
	if len(entries) != 1 {
		t.Fatal(entries)
	}
}

func TestCacheRefuses(t *testing.T) {
	env := newTestHost(t, nil)
	for _, j := range []cacheJob{
		{Project: "../x", Commit: commit, Command: "x"},
		{Project: "prj_1", Commit: "main", Command: "x"},
		{Project: "prj_1", Commit: commit, Command: " "},
	} {
		if _, err := env.h.cache(context.Background(), j); err == nil {
			t.Fatalf("queued %+v", j)
		}
	}
	// The build running is not queued again.
	env.h.building = &build{job: job()}
	env.h.cache(context.Background(), job())
	if len(env.h.builds) != 0 {
		t.Fatal(env.h.builds)
	}
}

func TestBuildCacheFails(t *testing.T) {
	cases := map[string]func(*testEnv, *fakeRail){
		"archive missing": func(e *testEnv, r *fakeRail) {
			r.archive = func(w http.ResponseWriter, _ *http.Request) { http.NotFound(w, nil) }
		},
		"rail down":  func(e *testEnv, r *fakeRail) { r.srv.Close() },
		"unpacking":  func(e *testEnv, _ *fakeRail) { e.sys.fail("/usr/bin/tar") },
		"postgres":   func(e *testEnv, _ *fakeRail) { e.sys.fail("run -d") },
		"no user":    func(e *testEnv, _ *fakeRail) { e.sys.fail("dscl . -list") },
		"no log":     func(e *testEnv, _ *fakeRail) { os.Chmod(e.h.dir("logs"), 0o500) },
		"cp":         func(e *testEnv, _ *fakeRail) { e.sys.fail("cp -c -R") },
		"no caches":  func(e *testEnv, _ *fakeRail) { os.Chmod(e.h.dir("caches"), 0o500) },
		"user stays": func(e *testEnv, _ *fakeRail) { e.sys.setOutput("dscl . -delete", "") },
		"setup": func(e *testEnv, _ *fakeRail) {
			e.sys.setHook(func(c Cmd, inner []string, _ string) ([]byte, error, bool) {
				if inner[0] == "/bin/sh" && inner[2] == "bin/setup" {
					return []byte("boom"), errors.New("exit status 1"), true
				}
				return nil, nil, false
			})
		},
		"unreadable": func(e *testEnv, _ *fakeRail) {
			hook := e.sys.hook
			e.sys.setHook(func(c Cmd, inner []string, dir string) ([]byte, error, bool) {
				out, err, ok := hook(c, inner, dir)
				if ok {
					os.Chmod(filepath.Join(filepath.Dir(dir), ".gradle/caches"), 0o000)
				}
				return out, err, ok
			})
		},
		"foreign it can't remove": func(e *testEnv, _ *fakeRail) {
			hook := e.sys.hook
			e.sys.setHook(func(c Cmd, inner []string, dir string) ([]byte, error, bool) {
				out, err, ok := hook(c, inner, dir)
				if ok {
					os.Chmod(filepath.Join(filepath.Dir(dir), "Library/Caches/CocoaPods"), 0o500)
				}
				return out, err, ok
			})
		},
		"old cache stays": func(e *testEnv, _ *fakeRail) {
			old := e.h.dir("caches", "prj_1", strings.Repeat("a", 40))
			os.MkdirAll(filepath.Join(old, "x", "y"), 0o700)
			os.Chmod(filepath.Join(old, "x"), 0o500)
		},
	}
	for name, setup := range cases {
		t.Run(name, func(t *testing.T) {
			env, rail := cacheHost(t)
			setup(env, rail)
			env.h.cache(context.Background(), job())
			env.h.nextBuild(context.Background())
			env.h.bg.Wait()
			if !strings.Contains(env.log.String(), "project prj_1's cache at "+commit+": ") {
				t.Fatal(env.log.String())
			}
		})
	}
}

func TestBuildGivesWay(t *testing.T) {
	env, _ := cacheHost(t)
	c := *env.h.cfg
	c.Runner = "/opt/rail/bin/rail-runner"
	writeConfig(t, env.cfg, c)
	hook := env.sys.hook
	running, release := make(chan struct{}), make(chan struct{})
	env.sys.setHook(func(c Cmd, inner []string, dir string) ([]byte, error, bool) {
		if len(inner) > 2 && inner[2] == "bin/setup" {
			close(running)
			// Killed, as stopping the build kills its user's processes.
			<-release
			return nil, errors.New("killed"), true
		}
		return hook(c, inner, dir)
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	env.h.ctx = ctx
	go env.h.runBuilds(ctx)
	env.h.cache(context.Background(), job())
	<-running
	go func() {
		eventually(t, "the build stopping", func() bool {
			env.h.mu.Lock()
			defer env.h.mu.Unlock()
			return env.h.building != nil && env.h.building.stopped
		})
		close(release)
	}()
	setVar(t, &quietAfterCreate, time.Hour)
	env.create(t, "sbx_1")
	if env.h.building != nil || !env.h.builds["prj_1"].same(job()) || !strings.Contains(env.log.String(), "gave way") {
		t.Fatal(env.h.builds, env.log.String())
	}
	// It waits while a sandbox runs.
	env.sys.setHook(hook)
	env.start(t, "sbx_1")
	env.h.nextBuild(ctx)
	if env.h.building != nil {
		t.Fatal("built while a sandbox ran")
	}
	// The tick finds it once nothing runs and the quiet is over.
	setVar(t, &buildTick, time.Millisecond)
	env.h.mu.Lock()
	env.h.quietUntil = time.Time{}
	env.h.mu.Unlock()
	env.sys.proc(0).exit(nil)
	eventually(t, "the build", func() bool { return env.h.cachedAt("prj_1") == commit })
	cancel()
}

func TestRunBuildsTick(t *testing.T) {
	env := newTestHost(t, nil)
	setVar(t, &buildTick, time.Millisecond)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	env.h.runBuilds(ctx)
}

func TestCloneCacheFails(t *testing.T) {
	env := newTestHost(t, nil)
	u := User{Name: "rail700", UID: 700, Home: filepath.Join(env.dir, "home")}
	if err := env.h.cloneCache(context.Background(), "prj_1", u, "/x"); err != nil {
		t.Fatal(err)
	}
	os.MkdirAll(env.h.dir("caches", "prj_1", commit, "home"), 0o700)
	env.sys.fail("chown")
	if err := env.h.cloneCache(context.Background(), "prj_1", u, "/x"); err == nil {
		t.Fatal("chown failed quietly")
	}
	env.sys.fail("cp -c -R")
	if err := env.h.cloneCache(context.Background(), "prj_1", u, "/x"); err == nil {
		t.Fatal("cp failed quietly")
	}
	// A cache of the home alone.
	env.sys.fails = map[string]error{}
	if err := env.h.cloneCache(context.Background(), "prj_1", u, "/x"); err != nil || len(env.sys.ran("chown -R -h")) != 2 {
		t.Fatal(err, env.sys.calls)
	}
	// A sandbox is still made without it.
	env.sys.fails = map[string]error{}
	env.sys.fail("cp -c -R")
	if _, err := env.h.create(context.Background(), createParams{Sandbox: "sbx_1", Path: filepath.Join(env.srv, "x"), Project: "prj_1"}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(env.log.String(), "cloning project prj_1's cache") {
		t.Fatal(env.log.String())
	}
}

var defaultOwner = owner

func TestOwner(t *testing.T) {
	st, _ := os.Stat(t.TempDir())
	if defaultOwner(st) != os.Getuid() {
		t.Fatal(defaultOwner(st))
	}
}
