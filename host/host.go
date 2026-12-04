package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

type Sandbox struct {
	ID      string `json:"id"`
	User    User   `json:"user"`
	Path    string `json:"path"`
	Scratch string `json:"scratch,omitempty"`
	Project string `json:"project,omitempty"`

	Active bool `json:"active,omitempty"`
}

type state struct {
	Sandboxes map[string]*Sandbox `json:"sandboxes"`

	Ready *User `json:"ready,omitempty"`
}

type Host struct {
	configPath string
	sys        System
	logger     *log.Logger
	http       *http.Client

	ctx context.Context

	bg sync.WaitGroup

	ops sync.Mutex

	pool sync.Mutex

	mu       sync.Mutex
	cfg      *Config
	st       state
	reserved map[int]bool
	conn     *controlConn

	chans map[uint32]*tcpChan
	dial  func(context.Context) (net.Conn, error)

	isolated bool

	gone []string

	builds   map[string]cacheJob
	building *build
	kick     chan struct{}

	creating int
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
		reserved:   map[int]bool{},
		chans:      map[uint32]*tcpChan{},
		dial:       dialSSH,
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
	return nil
}

func (h *Host) setup() error {
	for _, d := range []struct {
		path string
		mode os.FileMode
	}{
		{h.dir(), 0o700}, {h.dir("logs"), 0o700}, {h.dir("caches"), 0o700},

		{principalsDir, 0o755},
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

func (h *Host) recover(ctx context.Context) {
	users, err := h.listUsers(ctx)
	if err != nil {
		h.logf("listing users: %v", err)
		return
	}
	cfg := h.config()
	h.mu.Lock()
	held := map[int]bool{}
	for id, s := range h.st.Sandboxes {
		if users[s.User.UID] != s.User.Name {
			h.logf("sandbox %s's user %s is gone", id, s.User.Name)
			delete(h.st.Sandboxes, id)
			h.gone = append(h.gone, id)
			continue
		}
		held[s.User.UID] = true
		h.reserved[s.User.UID] = true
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

	for uid := cfg.UIDMin; uid <= cfg.UIDMax; uid++ {
		name, home := userName(uid), homesDir+"/"+userName(uid)
		if held[uid] || (users[uid] != name && (users[uid] != "" || !exists(home))) {
			continue
		}
		h.logf("deleting %s, which no sandbox holds", name)
		if err := h.removeUser(ctx, User{Name: name, UID: uid, Home: home}); err != nil {
			h.logf("%v", err)
		}
	}
}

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
	h.creating++
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		h.creating--
		h.mu.Unlock()
		h.wake()
	}()
	h.stopBuild()
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	if s != nil {
		s.Active = true
		h.save()
	}
	h.mu.Unlock()
	if s != nil {
		if err := writePrincipals(s.User); err != nil {
			return nil, err
		}
		return createResult{User: s.User.Name, Home: s.User.Home}, nil
	}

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
	if err := writePrincipals(*u); err != nil {
		_ = h.removeUser(ctx, *u)
		return nil, err
	}
	if err := h.writeShellEnv(ctx, cfg, *u); err != nil {
		_ = h.removeUser(ctx, *u)
		return nil, err
	}
	s = &Sandbox{ID: p.Sandbox, User: *u, Path: p.Path, Scratch: p.Scratch, Project: p.Project, Active: true}
	h.mu.Lock()
	h.st.Sandboxes[s.ID] = s
	h.save()
	h.mu.Unlock()

	if p.Project != "" {
		if err := h.cloneCache(ctx, p.Project, *u, p.Path); err != nil {

			h.logf("cloning project %s's cache for sandbox %s: %v", p.Project, s.ID, err)
		}
	}
	return createResult{User: u.Name, Home: u.Home}, nil
}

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

const staffGID = 20

var lchown = os.Lchown

type stopParams struct {
	Sandbox string `json:"sandbox"`
	GraceMs int    `json:"grace_ms"`
}

func (h *Host) stop(ctx context.Context, p stopParams) (any, error) {
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	h.mu.Unlock()
	if s == nil {
		return struct{}{}, nil
	}
	h.closeChannels(func(t *tcpChan) bool { return t.sandbox == s.ID }, "the sandbox stopped")
	h.killUser(ctx, s.User.UID, time.Duration(p.GraceMs)*time.Millisecond)
	h.mu.Lock()
	s.Active = false
	h.save()
	h.mu.Unlock()
	h.wake()
	return struct{}{}, nil
}

type deleteParams struct {
	Sandbox string `json:"sandbox"`
}

func (h *Host) delete(ctx context.Context, p deleteParams) (any, error) {
	h.mu.Lock()
	s := h.st.Sandboxes[p.Sandbox]
	h.mu.Unlock()
	if s == nil {
		return struct{}{}, nil
	}
	h.closeChannels(func(t *tcpChan) bool { return t.sandbox == s.ID }, "the sandbox was deleted")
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
	h.mu.Lock()
	delete(h.st.Sandboxes, s.ID)
	h.save()
	h.mu.Unlock()
	h.wake()
	return struct{}{}, nil
}

func (h *Host) active() bool {
	for _, s := range h.st.Sandboxes {
		if s.Active {
			return true
		}
	}
	return false
}

var principalsDir = "/etc/rail-host/principals"

func writePrincipals(u User) error {
	if err := writeRootFile(filepath.Join(principalsDir, u.Name), []byte(u.Name+"\n")); err != nil {
		return fmt.Errorf("writing %s's principals: %w", u.Name, err)
	}
	return nil
}

func (h *Host) writeShellEnv(ctx context.Context, cfg *Config, u User) error {
	var b strings.Builder
	for _, kv := range userEnv(cfg, u, nil) {
		k, v, _ := strings.Cut(kv, "=")
		switch k {
		case "HOME", "USER", "LOGNAME", "SHELL":
			continue
		}
		fmt.Fprintf(&b, "export %s=%s\n", k, shellQuote(v))
	}
	b.WriteString("[ -r \"$HOME/.rail-env\" ] && . \"$HOME/.rail-env\"\n")
	argv := asUser(u, u.Home, userEnv(cfg, u, nil), "/bin/sh", "-c", "umask 022 && cat > .zshenv")
	if _, err := h.sys.Run(ctx, Cmd{Argv: argv, Stdin: strings.NewReader(b.String())}); err != nil {
		return fmt.Errorf("writing %s's .zshenv: %w", u.Name, err)
	}
	return nil
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func writeRootFile(path string, data []byte) error {
	tmp := path + ".new"
	err := os.WriteFile(tmp, data, 0o644)
	if err == nil {
		err = os.Chmod(tmp, 0o644)
	}
	if err == nil {
		err = lchown(tmp, 0, 0)
	}
	if err == nil {
		err = os.Rename(tmp, path)
	}
	if err != nil {
		_ = os.Remove(tmp)
	}
	return err
}
