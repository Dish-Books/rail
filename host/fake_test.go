package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// fakeSys stands in for macOS: its users, pf, and the commands rail-host runs.
type fakeSys struct {
	mu      sync.Mutex
	calls   [][]string
	users   map[int]string
	admins  map[string]bool
	fails   map[string]error
	outputs map[string]string
	// pgrep finds processes this many more times.
	linger  int
	nextPid int
	started []Cmd
	procs   []*fakeProc
	alive   map[int]bool
	// Called first for every Run; ok says it handled it.
	hook func(c Cmd, inner []string, dir string) (out []byte, err error, ok bool)
}

func newFakeSys() *fakeSys {
	return &fakeSys{
		users:   map[int]string{0: "root", 501: "dishbooks"},
		admins:  map[string]bool{},
		fails:   map[string]error{},
		outputs: map[string]string{},
		nextPid: 1000,
		alive:   map[int]bool{},
	}
}

func (f *fakeSys) fail(substr string) { f.setFail(substr, errors.New(substr+" failed")) }

func (f *fakeSys) setFail(substr string, err error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.fails[substr] = err
}

func (f *fakeSys) setOutput(substr, out string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.outputs[substr] = out
}

func (f *fakeSys) setHook(hook func(c Cmd, inner []string, dir string) ([]byte, error, bool)) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.hook = hook
}

// ran reports the commands run whose joined argv contains substr.
func (f *fakeSys) ran(substr string) [][]string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out [][]string
	for _, c := range f.calls {
		if strings.Contains(strings.Join(c, " "), substr) {
			out = append(out, c)
		}
	}
	return out
}

// split takes a command apart into what asUser runs and from where.
func split(argv []string) (inner []string, dir string) {
	for i, a := range argv {
		if a == `cd "$0" && exec "$@"` {
			return argv[i+2:], argv[i+1]
		}
	}
	return argv, ""
}

func (f *fakeSys) Run(ctx context.Context, c Cmd) ([]byte, error) {
	inner, dir := split(c.Argv)
	joined := strings.Join(c.Argv, " ")
	f.mu.Lock()
	f.calls = append(f.calls, c.Argv)
	hook := f.hook
	f.mu.Unlock()
	if hook != nil {
		if out, err, ok := hook(c, inner, dir); ok {
			return out, err
		}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	for k, err := range f.fails {
		if strings.Contains(joined, k) {
			return nil, err
		}
	}
	for k, out := range f.outputs {
		if strings.Contains(joined, k) {
			return []byte(out), nil
		}
	}
	switch inner[0] {
	case "dscl":
		name := ""
		if len(inner) > 3 {
			name = strings.TrimPrefix(inner[3], "/Users/")
		}
		switch inner[2] {
		case "-list":
			var lines []string
			for uid, name := range f.users {
				lines = append(lines, fmt.Sprintf("%-20s %d", name, uid))
			}
			sort.Strings(lines)
			return []byte("junk\n" + strings.Join(lines, "\n") + "\nname notanumber\n"), nil
		case "-create":
			if len(inner) == 6 && inner[4] == "UniqueID" {
				uid, _ := strconv.Atoi(inner[5])
				f.users[uid] = name
			}
			if len(inner) == 6 && inner[4] == "NFSHomeDirectory" {
				return nil, os.MkdirAll(inner[5], 0o755)
			}
		case "-read":
			for uid, n := range f.users {
				if n == name {
					return []byte(fmt.Sprintf("UniqueID: %d\n", uid)), nil
				}
			}
			return nil, errors.New("eDSRecordNotFound")
		case "-delete":
			for uid, n := range f.users {
				if n == name {
					delete(f.users, uid)
				}
			}
		}
	case "chmod":
		mode, _ := strconv.ParseUint(inner[1], 8, 32)
		return nil, os.Chmod(inner[2], os.FileMode(mode))
	case "dseditgroup":
		if f.admins[inner[4]] {
			return nil, nil
		}
		return nil, errors.New("dseditgroup: not a member")
	case "pgrep":
		if f.linger > 0 {
			f.linger--
			return []byte("123\n"), nil
		}
		return nil, errors.New("pgrep: exit status 1")
	case "sysctl":
		return []byte("17179869184\n"), nil
	case "pfctl":
		switch joined {
		case "pfctl -s rules":
			return []byte(`anchor "com.apple/*" all` + "\n"), nil
		case "pfctl -a " + pfAnchor + " -s rules":
			return []byte("block return out quick proto tcp ...\n"), nil
		}
	case "cp":
		return nil, copyTree(inner[3], inner[4])
	case "/bin/sh":
		if strings.Contains(inner[2], "/usr/bin/tar") {
			if err := os.Mkdir(filepath.Join(dir, "checkout"), 0o755); err != nil {
				return nil, err
			}
			data, _ := io.ReadAll(c.Stdin)
			return nil, os.WriteFile(filepath.Join(dir, "checkout", "ARCHIVE"), data, 0o644)
		}
	}
	return nil, nil
}

// copyTree copies as cp -R does: src's contents into dst when src ends in a
// slash, src as dst otherwise.
func copyTree(src, dst string) error {
	if !strings.HasSuffix(src, "/") {
		if err := os.Mkdir(dst, 0o755); err != nil {
			return err
		}
	}
	src = strings.TrimSuffix(src, "/")
	return filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, path)
		to := filepath.Join(dst, rel)
		switch {
		case rel == ".":
			return nil
		case d.Type()&fs.ModeSymlink != 0:
			link, _ := os.Readlink(path)
			return os.Symlink(link, to)
		case d.IsDir():
			return os.MkdirAll(to, 0o755)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return os.WriteFile(to, data, 0o644)
	})
}

func (f *fakeSys) Start(c Cmd) (Proc, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, c.Argv)
	joined := strings.Join(c.Argv, " ")
	for k, err := range f.fails {
		if strings.Contains(joined, k) {
			return nil, err
		}
	}
	f.nextPid++
	p := &fakeProc{pid: f.nextPid, done: make(chan error, 1), sys: f}
	f.started = append(f.started, c)
	f.procs = append(f.procs, p)
	f.alive[p.pid] = true
	return p, nil
}

func (f *fakeSys) Alive(pid int) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.alive[pid]
}

func (f *fakeSys) setAlive(pid int, alive bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.alive[pid] = alive
}

func (f *fakeSys) lastStarted() Cmd {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.started[len(f.started)-1]
}

func (f *fakeSys) proc(i int) *fakeProc {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.procs[i]
}

type fakeProc struct {
	pid  int
	done chan error
	sys  *fakeSys
}

func (p *fakeProc) Pid() int    { return p.pid }
func (p *fakeProc) Wait() error { return <-p.done }

func (p *fakeProc) exit(err error) {
	p.sys.setAlive(p.pid, false)
	p.done <- err
}

// syncBuffer is a log both the test and rail-host's goroutines use.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// shortDir is a temporary folder short enough for unix sockets, which macOS
// caps at 104 bytes.
func shortDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "rh")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
			if err == nil && d.IsDir() {
				os.Chmod(path, 0o755)
			}
			return nil
		})
		os.RemoveAll(dir)
	})
	return dir
}

type testEnv struct {
	h    *Host
	sys  *fakeSys
	log  *syncBuffer
	dir  string
	cfg  string
	srv  string
	uid  int
	owns []string
}

// writeConfig writes c as a test's config file.
func writeConfig(t *testing.T, path string, c any) {
	t.Helper()
	data, _ := json.Marshal(c)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
}

// newTestHost is a Host on a fake Mac, its state in a temporary folder, pf
// loaded, and files the test makes counted as the first sandbox user's.
func newTestHost(t *testing.T, edit func(*Config)) *testEnv {
	t.Helper()
	dir := shortDir(t)
	cfg := Config{
		URL:       "ws://127.0.0.1:1/sandbox/socket",
		HostToken: "host-token",
		StateDir:  filepath.Join(dir, "state"),
		PathRoots: []string{filepath.Join(dir, "srv")},
	}
	if edit != nil {
		edit(&cfg)
	}
	path := filepath.Join(dir, "config.json")
	writeConfig(t, path, cfg)
	loaded, err := loadConfig(path, 1000)
	if err != nil {
		t.Fatal(err)
	}
	homes := filepath.Join(dir, "Users")
	os.MkdirAll(homes, 0o755)

	env := &testEnv{sys: newFakeSys(), log: &syncBuffer{}, dir: dir, cfg: path, srv: filepath.Join(dir, "srv")}
	setVar(t, &homesDir, homes)
	setVar(t, &killPoll, time.Millisecond)
	setVar(t, &adoptPoll, time.Millisecond)
	setVar(t, &exitWait, 20*time.Millisecond)
	setVar(t, &pingFloor, 20*time.Millisecond)
	setVar(t, &quietAfterCreate, 0)
	setVar(t, &isolateRetry, time.Millisecond)
	setVar(t, &minBackoff, time.Millisecond)
	setVar(t, &maxBackoff, 4*time.Millisecond)
	setVar(t, &readyPoll, time.Millisecond)
	setVar(t, &dialPort, func(int) error { return nil })
	var chownMu sync.Mutex
	setVar(t, &lchown, func(path string, uid, gid int) error {
		chownMu.Lock()
		defer chownMu.Unlock()
		env.owns = append(env.owns, fmt.Sprintf("%s %d:%d", path, uid, gid))
		return nil
	})
	me := os.Getuid()
	setVar(t, &owner, func(st fs.FileInfo) int {
		if uid := int(st.Sys().(*syscall.Stat_t).Uid); uid != me {
			return uid
		}
		return loaded.UIDMin
	})
	env.uid = loaded.UIDMin
	env.h = newHost(loaded, path, env.sys, log.New(env.log, "", 0))
	env.h.isolated = true
	// Last in, first run: before the variables above go back.
	t.Cleanup(func() {
		env.sys.mu.Lock()
		procs := env.sys.procs
		for pid := range env.sys.alive {
			env.sys.alive[pid] = false
		}
		env.sys.mu.Unlock()
		for _, p := range procs {
			select {
			case p.done <- nil:
			default:
			}
		}
		env.h.bg.Wait()
	})
	if err := env.h.setup(); err != nil {
		t.Fatal(err)
	}
	return env
}

func setVar[T any](t *testing.T, v *T, to T) {
	t.Helper()
	was := *v
	*v = to
	t.Cleanup(func() { *v = was })
}

// eventually waits for cond, failing the test after a few seconds.
func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(time.Millisecond)
	}
}
