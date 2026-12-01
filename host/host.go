package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Sandbox is a sandbox rail-host holds a user for.
type Sandbox struct {
	ID      string `json:"id"`
	User    User   `json:"user"`
	Path    string `json:"path"`
	Scratch string `json:"scratch,omitempty"`
	Project string `json:"project,omitempty"`
	// The runner's, while it runs; kept so a restarted rail-host knows it.
	PID int `json:"pid,omitempty"`
}

// state is what rail-host keeps across restarts, in <state_dir>/state.json.
type state struct {
	Sandboxes map[string]*Sandbox `json:"sandboxes"`
	// A user made ahead, so a sandbox doesn't wait for one.
	Ready *User `json:"ready,omitempty"`
}

// running is a sandbox's runner.
type running struct {
	proc Proc
	// Rail asked for it to go, so its exit is no news.
	expected bool
}

// Host is rail-host: the sandboxes it holds, and the work it does for Rail.
type Host struct {
	configPath string
	sys        System
	logger     *log.Logger
	http       *http.Client

	// ctx is Run's: calls outlive the connection they came on.
	ctx context.Context
	// bg is the work Run started, which tests wait for.
	bg sync.WaitGroup

	// ops runs Rail's calls one at a time.
	ops sync.Mutex
	// pool is held while the ready user is made or taken.
	pool sync.Mutex

	mu       sync.Mutex
	cfg      *Config
	st       state
	runners  map[string]*running
	relays   map[string]*relay
	reserved map[int]bool
	conn     *controlConn
	// The pf anchor is loaded; no user is made until it is.
	isolated bool
	// Sandboxes found gone at start, which Rail hears of once it says welcome.
	gone []string

	// Project caches: the builds waiting, by project, and the one running.
	builds   map[string]cacheJob
	building *build
	kick     chan struct{}
	// No build starts before this: a sandbox was just made, and its start is
	// on its way.
	quietUntil time.Time
}

var sandboxID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

func newHost(cfg *Config, configPath string, sys System, logger *log.Logger) *Host {
	return &Host{
		configPath: configPath,
		sys:        sys,
		logger:     logger,
		http:       &http.Client{},
		ctx:        context.Background(),
		cfg:        cfg,
		st:         state{Sandboxes: map[string]*Sandbox{}},
		runners:    map[string]*running{},
		relays:     map[string]*relay{},
		reserved:   map[int]bool{},
		builds:     map[string]cacheJob{},
		kick:       make(chan struct{}, 1),
	}
}

func (h *Host) logf(format string, args ...any) { h.logger.Printf(format, args...) }

func (h *Host) config() *Config {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.cfg
}

// reload reads the config file again, keeping the last one if it can't. A
// new developer_dir or env applies from the next start.
func (h *Host) reload() *Config {
	cfg, err := loadConfig(h.configPath, os.Geteuid())
	if err != nil {
		h.logf("keeping the config rail-host has: %v", err)
		return h.config()
	}
	h.mu.Lock()
	old := h.cfg
	h.cfg = cfg
	h.mu.Unlock()
	if old.Slots != cfg.Slots || old.CPUs != cfg.CPUs || old.MemoryGB != cfg.MemoryGB {
		hello := h.hello(h.ctx)
		h.emit(capacityMsg{T: "capacity", CPUs: hello.CPUs, MemoryGB: hello.MemoryGB, Slots: hello.Slots})
	}
	return cfg
}

func (h *Host) dir(parts ...string) string {
	return filepath.Join(append([]string{h.config().StateDir}, parts...)...)
}

// Run serves Rail until ctx ends.
func (h *Host) Run(ctx context.Context) error {
	h.ctx = ctx
	if err := h.setup(); err != nil {
		return err
	}
	if err := h.load(); err != nil {
		return err
	}
	h.recover(ctx)
	h.background(func() { h.isolate(ctx) })
	h.background(func() { h.runBuilds(ctx) })
	h.controlLoop(ctx)
	// Runners outlive rail-host; their relays come back when it does.
	h.mu.Lock()
	for _, r := range h.relays {
		r.close()
	}
	h.mu.Unlock()
	return nil
}

// setup makes rail-host's folders.
func (h *Host) setup() error {
	for _, d := range []struct {
		path string
		mode os.FileMode
	}{
		// Sandbox users reach their relay sockets and the runner through it.
		{h.dir(), 0o755}, {h.dir("relay"), 0o755}, {h.dir("bin"), 0o755},
		{h.dir("logs"), 0o700}, {h.dir("caches"), 0o700},
	} {
		if err := os.MkdirAll(d.path, d.mode); err != nil {
			return err
		}
		if err := os.Chmod(d.path, d.mode); err != nil {
			return err
		}
	}
	return nil
}

func (h *Host) background(f func()) {
	h.bg.Add(1)
	go func() {
		defer h.bg.Done()
		f()
	}()
}

func (h *Host) load() error {
	data, err := os.ReadFile(h.dir("state.json"))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var st state
	if err := json.Unmarshal(data, &st); err != nil {
		return fmt.Errorf("state %s: %w", h.dir("state.json"), err)
	}
	if st.Sandboxes == nil {
		st.Sandboxes = map[string]*Sandbox{}
	}
	h.mu.Lock()
	h.st = st
	h.mu.Unlock()
	return nil
}

// save writes the state; the caller holds mu.
func (h *Host) save() {
	data, _ := json.MarshalIndent(h.st, "", "  ")
	path := filepath.Join(h.cfg.StateDir, "state.json")
	if err := os.WriteFile(path+".new", data, 0o600); err != nil {
		h.logf("saving state: %v", err)
		return
	}
	if err := os.Rename(path+".new", path); err != nil {
		h.logf("saving state: %v", err)
	}
}

// recover takes back what rail-host held before it restarted: runners still
// running are watched and relayed again; sandboxes whose user went are
// dropped, and Rail is told; users in the range that nothing holds, left by a
// build or a crash, are deleted.
func (h *Host) recover(ctx context.Context) {
	users, err := h.listUsers(ctx)
	if err != nil {
		h.logf("listing users: %v", err)
		return
	}
	cfg := h.config()
	h.mu.Lock()
	held := map[int]bool{}
	var relayed []*Sandbox
	for id, s := range h.st.Sandboxes {
		if users[s.User.UID] != s.User.Name {
			h.logf("sandbox %s's user %s is gone", id, s.User.Name)
			delete(h.st.Sandboxes, id)
			h.gone = append(h.gone, id)
			continue
		}
		held[s.User.UID] = true
		h.reserved[s.User.UID] = true
		if s.PID > 0 && h.sys.Alive(s.PID) {
			r := &running{proc: &adopted{pid: s.PID, sys: h.sys}}
			h.runners[id] = r
			relayed = append(relayed, s)
			h.background(func() { h.watch(id, r) })
		} else {
			s.PID = 0
		}
	}
	if r := h.st.Ready; r != nil {
		if users[r.UID] == r.Name {
			held[r.UID] = true
			h.reserved[r.UID] = true
		} else {
			h.st.Ready = nil
		}
	}
	h.save()
	h.mu.Unlock()

	for _, s := range relayed {
		rl, err := h.listenRelay(s)
		if err != nil {
			h.logf("relay for sandbox %s: %v", s.ID, err)
			continue
		}
		h.mu.Lock()
		h.relays[s.ID] = rl
		h.mu.Unlock()
	}
	for uid, name := range users {
		if uid >= cfg.UIDMin && uid <= cfg.UIDMax && !held[uid] && name == userName(uid) {
			h.logf("deleting %s, which no sandbox holds", name)
			if err := h.removeUser(ctx, User{Name: name, UID: uid, Home: homesDir + "/" + name}); err != nil {
				h.logf("%v", err)
			}
		}
	}
}

// fillPool makes the ready user if there is none.
func (h *Host) fillPool(ctx context.Context) {
	h.pool.Lock()
	defer h.pool.Unlock()
	h.mu.Lock()
	ok := h.isolated && h.st.Ready == nil
	h.mu.Unlock()
	if !ok {
		return
	}
	u, err := h.addUser(ctx)
	if err != nil {
		h.logf("making the ready user: %v", err)
		return
	}
	h.mu.Lock()
	h.st.Ready = u
	h.save()
	h.mu.Unlock()
}

// takeUser hands over the ready user, or makes one, and makes the next.
func (h *Host) takeUser(ctx context.Context) (*User, error) {
	h.mu.Lock()
	isolated := h.isolated
	h.mu.Unlock()
	if !isolated {
		return nil, errors.New("the pf anchor that keeps sandbox users off the local network isn't loaded yet")
	}
	h.pool.Lock()
	h.mu.Lock()
	u := h.st.Ready
	h.st.Ready = nil
	h.save()
	h.mu.Unlock()
	var err error
	if u == nil {
		u, err = h.addUser(ctx)
	}
	h.pool.Unlock()
	h.background(func() { h.fillPool(h.ctx) })
	return u, err
}

type createParams struct {
	Sandbox string `json:"sandbox"`
	Path    string `json:"path"`
	Scratch string `json:"scratch"`
	Project string `json:"project"`
}

type createResult struct {
	User string `json:"user"`
	Home string `json:"home"`
}

// create makes the sandbox's user, its checkout's and scratch folders, and
// clones its project's cache in.
func (h *Host) create(ctx context.Context, p createParams) (any, error) {
	if !sandboxID.MatchString(p.Sandbox) {
		return nil, fmt.Errorf("bad sandbox id %q", p.Sandbox)
	}
	cfg := h.reload()
	for _, path := range []string{p.Path, p.Scratch} {
		if path != "" && !under(path, cfg.PathRoots) {
			return nil, fmt.Errorf("%q is not under %s", path, strings.Join(cfg.PathRoots, " or "))
		}
	}
	if p.Path == "" {
		return nil, errors.New("create needs the checkout's path")
	}
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	h.mu.Unlock()
	if s != nil {
		return createResult{User: s.User.Name, Home: s.User.Home}, nil
	}

	h.stopBuild()
	u, err := h.takeUser(ctx)
	if err != nil {
		return nil, err
	}
	for _, path := range []string{p.Path, p.Scratch} {
		if path == "" {
			continue
		}
		if err := ownedDir(path, u.UID); err != nil {
			_ = h.removeUser(ctx, *u)
			return nil, err
		}
	}
	s = &Sandbox{ID: p.Sandbox, User: *u, Path: p.Path, Scratch: p.Scratch, Project: p.Project}
	h.mu.Lock()
	h.st.Sandboxes[s.ID] = s
	h.save()
	h.mu.Unlock()

	if p.Project != "" {
		if err := h.cloneCache(ctx, p.Project, *u, p.Path); err != nil {
			// A task without the cache still runs, only slower.
			h.logf("cloning project %s's cache for sandbox %s: %v", p.Project, s.ID, err)
		}
	}
	return createResult{User: u.Name, Home: u.Home}, nil
}

// How long after a create or start no cache build starts.
var quietAfterCreate = time.Minute

// under reports whether path is a clean absolute path strictly inside one of
// roots.
func under(path string, roots []string) bool {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return false
	}
	for _, r := range roots {
		if strings.HasPrefix(path, r+"/") {
			return true
		}
	}
	return false
}

// ownedDir makes path, its parents root's, and gives path to uid alone. One
// that is there already is left from a sandbox rail-host no longer holds, and
// goes first.
func ownedDir(path string, uid int) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.RemoveAll(path); err != nil {
		return err
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		return fmt.Errorf("making the sandbox's folder: %w", err)
	}
	return lchown(path, uid, staffGID)
}

// staffGID is macOS's staff group, every sandbox user's primary group.
const staffGID = 20

// lchown is os.Lchown; a variable so the tests, which aren't root, can watch
// it.
var lchown = os.Lchown

type startParams struct {
	Sandbox string            `json:"sandbox"`
	Token   string            `json:"token"`
	Env     map[string]string `json:"env"`
	// What the project's .rail/sandbox.yml asks for, and how long they have to
	// answer.
	Containers []containerSpec `json:"containers"`
	ReadyMs    int             `json:"ready_ms"`
}

type startResult struct {
	PID int `json:"pid"`
}

// start starts the sandbox's containers in the Mac's Docker, waits for them,
// and starts its runner as its user, stopping one that runs.
func (h *Host) start(ctx context.Context, p startParams) (any, error) {
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	h.mu.Unlock()
	if s == nil {
		return nil, fmt.Errorf("no sandbox %q: create it first", p.Sandbox)
	}
	if p.Token == "" {
		return nil, errors.New("start needs the sandbox's token")
	}
	cfg := h.reload()
	h.stopBuild()
	h.stopRunner(ctx, s, 10*time.Second)

	runner, err := h.runner(ctx)
	if err != nil {
		return nil, err
	}
	rl, err := h.listenRelay(s)
	if err != nil {
		return nil, err
	}
	h.mu.Lock()
	if old := h.relays[s.ID]; old != nil {
		old.close()
	}
	h.relays[s.ID] = rl
	h.mu.Unlock()

	if err := h.startContainers(ctx, cfg, s.ID, p.Containers, p.ReadyMs); err != nil {
		return nil, err
	}
	env := map[string]string{}
	for k, v := range p.Env {
		env[k] = v
	}
	env["RAIL_SANDBOX_URL"] = cfg.runnerURL()
	env["RAIL_SANDBOX_TOKEN"] = p.Token
	env["RAIL_SANDBOX_UNIX_SOCKET"] = rl.path

	logFile, err := os.OpenFile(h.dir("logs", s.ID+".log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return nil, err
	}
	defer logFile.Close()
	proc, err := h.sys.Start(Cmd{Argv: asUser(s.User, s.User.Home, userEnv(cfg, s.User, env), runner), Stdout: logFile})
	if err != nil {
		return nil, fmt.Errorf("starting the runner: %w", err)
	}
	r := &running{proc: proc}
	h.mu.Lock()
	h.runners[s.ID] = r
	s.PID = proc.Pid()
	h.save()
	h.mu.Unlock()
	h.background(func() { h.watch(s.ID, r) })
	h.logf("started sandbox %s's runner as %s, pid %d", s.ID, s.User.Name, s.PID)
	return startResult{PID: s.PID}, nil
}

// watch waits for a runner to exit, and tells Rail when nobody asked it to.
func (h *Host) watch(id string, r *running) {
	err := r.proc.Wait()
	h.mu.Lock()
	if h.runners[id] != r {
		h.mu.Unlock()
		return
	}
	delete(h.runners, id)
	if s := h.st.Sandboxes[id]; s != nil {
		s.PID = 0
		h.save()
	}
	expected := r.expected
	h.mu.Unlock()
	h.wake()
	if expected {
		return
	}
	reason := "the runner exited"
	if err != nil {
		reason += ": " + err.Error()
	}
	h.logf("sandbox %s: %s", id, reason)
	h.emit(stateMsg{T: "state", Sandbox: id, State: "stopped", Reason: reason})
}

// How long past its grace a stopped runner's exit is waited for.
var exitWait = 5 * time.Second

// stopRunner stops s's user's processes, its runner's among them, and waits
// for the runner's exit to be seen.
func (h *Host) stopRunner(ctx context.Context, s *Sandbox, grace time.Duration) {
	h.mu.Lock()
	r := h.runners[s.ID]
	if r != nil {
		r.expected = true
	}
	h.mu.Unlock()
	h.killUser(ctx, s.User.UID, grace)
	if r == nil {
		return
	}
	deadline := time.After(grace + exitWait)
	for {
		h.mu.Lock()
		still := h.runners[s.ID] == r
		h.mu.Unlock()
		if !still {
			return
		}
		select {
		case <-deadline:
			// Gone or not, it is no longer this sandbox's runner.
			h.mu.Lock()
			if h.runners[s.ID] == r {
				delete(h.runners, s.ID)
				s.PID = 0
				h.save()
			}
			h.mu.Unlock()
			return
		case <-time.After(killPoll):
		}
	}
}

type stopParams struct {
	Sandbox string `json:"sandbox"`
	GraceMs int    `json:"grace_ms"`
}

// stop stops the sandbox's processes and containers, and keeps its user, its
// home and its containers' volumes.
func (h *Host) stop(ctx context.Context, p stopParams) (any, error) {
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	h.mu.Unlock()
	if s == nil {
		return struct{}{}, nil
	}
	h.stopRunner(ctx, s, time.Duration(p.GraceMs)*time.Millisecond)
	h.closeRelay(s.ID)
	// Its next start, or the next sandbox's, sweeps any left.
	if err := h.removeContainers(ctx, h.config(), s.ID, false); err != nil {
		h.logf("sandbox %s: %v", s.ID, err)
	}
	h.wake()
	return struct{}{}, nil
}

type deleteParams struct {
	Sandbox string `json:"sandbox"`
}

// delete stops the sandbox's processes and deletes its user, its home, its
// folders, and its containers and their volumes.
func (h *Host) delete(ctx context.Context, p deleteParams) (any, error) {
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	h.mu.Unlock()
	if s == nil {
		return struct{}{}, nil
	}
	h.stopRunner(ctx, s, 2*time.Second)
	h.closeRelay(s.ID)
	// A Docker that can't be reached keeps them, which the log says; the user
	// and its home go all the same.
	if err := h.removeContainers(ctx, h.config(), s.ID, true); err != nil {
		h.logf("sandbox %s: %v", s.ID, err)
	}
	if err := h.removeUser(ctx, s.User); err != nil {
		return nil, err
	}
	for _, path := range []string{s.Path, s.Scratch} {
		if path != "" {
			if err := os.RemoveAll(path); err != nil {
				return nil, err
			}
		}
	}
	_ = os.Remove(h.dir("logs", s.ID+".log"))
	h.mu.Lock()
	delete(h.st.Sandboxes, s.ID)
	h.save()
	h.mu.Unlock()
	h.wake()
	return struct{}{}, nil
}

func (h *Host) closeRelay(id string) {
	h.mu.Lock()
	rl := h.relays[id]
	delete(h.relays, id)
	h.mu.Unlock()
	if rl != nil {
		rl.close()
	}
}

// anyRunning reports whether any sandbox's runner runs.
func (h *Host) anyRunning() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.runners) > 0
}

// adopted is a runner started before rail-host restarted, which it can't wait
// on, only look for.
type adopted struct {
	pid int
	sys System
}

// How often an adopted runner is looked for.
var adoptPoll = 2 * time.Second

func (a *adopted) Pid() int { return a.pid }

func (a *adopted) Wait() error {
	for a.sys.Alive(a.pid) {
		time.Sleep(adoptPoll)
	}
	return nil
}
