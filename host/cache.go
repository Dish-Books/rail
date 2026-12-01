package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// cacheJob is a project's cache to build: its setup command, run on its
// default branch at commit, beside the containers its sandboxes get there.
type cacheJob struct {
	Project    string          `json:"project"`
	Commit     string          `json:"commit"`
	Command    string          `json:"command"`
	Containers []containerSpec `json:"containers"`
	ReadyMs    int             `json:"ready_ms"`
}

// same reports whether j builds what o does: the same command at the same
// commit, which fixes what its containers are.
func (j cacheJob) same(o cacheJob) bool {
	return j.Project == o.Project && j.Commit == o.Commit && j.Command == o.Command
}

// build is the cache build running.
type build struct {
	job    cacheJob
	cancel context.CancelFunc
	done   chan struct{}
	// A sandbox needed the Mac, so it goes back in line.
	stopped bool
}

var commitRE = regexp.MustCompile(`^[0-9a-f]{40}([0-9a-f]{24})?$`)

// cache queues j unless its project's cache is at its commit already.
func (h *Host) cache(_ context.Context, j cacheJob) (any, error) {
	switch {
	case !sandboxID.MatchString(j.Project):
		return nil, fmt.Errorf("bad project %q", j.Project)
	case !commitRE.MatchString(j.Commit):
		return nil, fmt.Errorf("bad commit %q", j.Commit)
	case strings.TrimSpace(j.Command) == "":
		return nil, errors.New("cache needs the project's setup command")
	}
	if h.cachedAt(j.Project) == j.Commit {
		return map[string]string{"state": "cached"}, nil
	}
	h.mu.Lock()
	if b := h.building; b == nil || !b.job.same(j) {
		h.builds[j.Project] = j
	}
	h.mu.Unlock()
	h.wake()
	return map[string]string{"state": "queued"}, nil
}

// cachedAt is the commit project's cache was built at, or "".
func (h *Host) cachedAt(project string) string {
	entries, _ := os.ReadDir(h.dir("caches", project))
	for _, e := range entries {
		if commitRE.MatchString(e.Name()) {
			return e.Name()
		}
	}
	return ""
}

func (h *Host) wake() {
	select {
	case h.kick <- struct{}{}:
	default:
	}
}

// How often the builder looks for work it wasn't woken for.
var buildTick = time.Minute

// runBuilds builds caches one at a time, only while no sandbox runs: the Mac
// is the task's.
func (h *Host) runBuilds(ctx context.Context) {
	t := time.NewTicker(buildTick)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-h.kick:
		case <-t.C:
		}
		h.nextBuild(ctx)
	}
}

func (h *Host) nextBuild(ctx context.Context) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.building != nil || len(h.runners) > 0 || len(h.builds) == 0 || !h.isolated || time.Now().Before(h.quietUntil) {
		return
	}
	var j cacheJob
	for _, j = range h.builds {
		break
	}
	delete(h.builds, j.Project)
	bctx, cancel := context.WithCancel(ctx)
	b := &build{job: j, cancel: cancel, done: make(chan struct{})}
	h.building = b
	h.background(func() {
		defer close(b.done)
		err := h.buildCache(bctx, j)
		cancel()
		h.mu.Lock()
		h.building = nil
		stopped := b.stopped
		if _, newer := h.builds[j.Project]; stopped && !newer {
			h.builds[j.Project] = j
		}
		h.mu.Unlock()
		switch {
		case stopped:
			h.logf("project %s's cache build gave way to a sandbox", j.Project)
		case err != nil:
			h.logf("project %s's cache at %s: %v", j.Project, j.Commit, err)
			h.emit(cachedMsg{T: "cached", Project: j.Project, Commit: j.Commit, Error: err.Error()})
		default:
			h.logf("project %s's cache is at %s", j.Project, j.Commit)
			h.emit(cachedMsg{T: "cached", Project: j.Project, Commit: j.Commit, OK: true})
		}
		h.wake()
	})
}

// stopBuild stops the cache build, if one runs, and waits for its user to be
// gone, so a sandbox has the Mac to itself.
func (h *Host) stopBuild() {
	h.mu.Lock()
	// Its start is on its way: a build must not take the Mac in between.
	h.quietUntil = time.Now().Add(quietAfterCreate)
	b := h.building
	if b != nil {
		b.stopped = true
	}
	h.mu.Unlock()
	if b != nil {
		b.cancel()
		<-b.done
	}
}

// buildCache runs j's setup command as a user of its own on a copy of the
// default branch, then keeps what the config's cache paths name.
func (h *Host) buildCache(ctx context.Context, j cacheJob) (err error) {
	cfg := h.reload()
	u, err := h.takeUser(ctx)
	if err != nil {
		return err
	}
	cleanup := context.WithoutCancel(ctx)
	owner := "cache-" + j.Project
	defer func() {
		// The build's containers and data are its alone.
		if rerr := h.removeContainers(cleanup, cfg, owner, true); err == nil {
			err = rerr
		}
		if rerr := h.removeUser(cleanup, *u); err == nil {
			err = rerr
		}
	}()
	log, err := os.OpenFile(h.dir("logs", "cache-"+j.Project+".log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	defer log.Close()
	fmt.Fprintf(log, "project %s at %s, as %s: %s\n", j.Project, j.Commit, u.Name, j.Command)

	if err := h.fetchArchive(ctx, cfg, j, *u); err != nil {
		return err
	}
	if err := h.startContainers(ctx, cfg, owner, j.Containers, j.ReadyMs); err != nil {
		return err
	}
	checkout := filepath.Join(u.Home, "checkout")
	run, cancel := context.WithTimeout(ctx, time.Duration(cfg.CacheTimeoutMinutes)*time.Minute)
	defer cancel()
	out, err := h.sys.Run(run, Cmd{Argv: asUser(*u, checkout, userEnv(cfg, *u, nil), "/bin/sh", "-c", j.Command)})
	log.Write(out)
	if err != nil {
		return fmt.Errorf("the setup command failed: %w", err)
	}
	// Nothing of the user's may change what is kept while it is copied.
	h.killUser(cleanup, u.UID, 10*time.Second)
	return h.saveCache(ctx, cfg, j, *u, checkout)
}

// fetchArchive unpacks the project's default branch at j's commit, as Rail
// serves it, into the user's ~/checkout. It is unpacked as the user, so
// nothing in it can land where the user couldn't write.
func (h *Host) fetchArchive(ctx context.Context, cfg *Config, j cacheJob, u User) error {
	q := url.Values{"project": {j.Project}, "commit": {j.Commit}}
	resp, err := h.get(ctx, cfg, "/host/archive?"+q.Encode(), nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("Rail answered %s for project %s at %s", resp.Status, j.Project, j.Commit)
	}
	argv := asUser(u, u.Home, userEnv(cfg, u, nil), "/bin/sh", "-c", "mkdir checkout && exec /usr/bin/tar -x -f - -C checkout")
	_, err = h.sys.Run(ctx, Cmd{Argv: argv, Stdin: resp.Body})
	return err
}

// get fetches <url><path> from Rail, as the host.
func (h *Host) get(ctx context.Context, cfg *Config, path string, hdr http.Header) (*http.Response, error) {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, cfg.httpURL(path), nil)
	for k, v := range hdr {
		req.Header[k] = v
	}
	setAuth(cfg, req.Header)
	req.Header.Set("X-Rail-Host", version)
	return h.http.Do(req)
}

// saveCache keeps what the cache paths name, as APFS clones, as the
// project's cache at j's commit, and drops the one before.
func (h *Host) saveCache(ctx context.Context, cfg *Config, j cacheJob, u User, checkout string) error {
	root := h.dir("caches", j.Project)
	tmp := filepath.Join(root, j.Commit+".new")
	err := os.RemoveAll(tmp)
	if err == nil {
		err = os.MkdirAll(tmp, 0o700)
	}
	if err != nil {
		return err
	}
	parts := []struct {
		from string
		rels []string
		to   string
	}{{u.Home, cfg.CacheHome, "home"}, {checkout, cfg.CacheCheckout, "checkout"}}
	for _, p := range parts {
		for _, rel := range p.rels {
			src := filepath.Join(p.from, rel)
			if !ownedPath(p.from, rel, u.UID) {
				continue
			}
			if err := sanitize(src, u.UID); err != nil {
				return err
			}
			dst := filepath.Join(tmp, p.to, rel)
			err := os.MkdirAll(filepath.Dir(dst), 0o700)
			if err == nil {
				_, err = h.sys.Run(ctx, Cmd{Argv: []string{"cp", "-c", "-R", src, dst}})
			}
			if err != nil {
				return err
			}
		}
	}
	entries, _ := os.ReadDir(root)
	for _, e := range entries {
		if e.Name() != filepath.Base(tmp) {
			err = errors.Join(err, os.RemoveAll(filepath.Join(root, e.Name())))
		}
	}
	if err == nil {
		err = os.Rename(tmp, filepath.Join(root, j.Commit))
	}
	return err
}

// ownedPath reports whether base/rel is a folder reached through folders
// only uid owns, none of them a symlink. A build user could otherwise point
// a cache path at a folder of root's, which root would then copy for the
// next user.
func ownedPath(base, rel string, uid int) bool {
	p := base
	for _, part := range strings.Split(rel, "/") {
		p = filepath.Join(p, part)
		st, err := os.Lstat(p)
		if err != nil || !st.IsDir() || owner(st) != uid {
			return false
		}
	}
	return true
}

// owner is st's owner's UID; a variable so the tests, which can't make files
// for other users, can say whose theirs are.
var owner = func(st fs.FileInfo) int {
	return int(st.Sys().(*syscall.Stat_t).Uid)
}

// sanitize removes from root what a cache must not carry to the next user:
// anything uid doesn't own, hard links (which could be to a file of root's),
// and anything but folders, files and symlinks.
func sanitize(root string, uid int) error {
	return filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		var st fs.FileInfo
		if err == nil {
			st, err = d.Info()
		}
		if err != nil {
			return err
		}
		mode := st.Mode()
		keep := owner(st) == uid &&
			(mode.IsDir() || mode&fs.ModeSymlink != 0 || (mode.IsRegular() && uint64(st.Sys().(*syscall.Stat_t).Nlink) == 1))
		if keep {
			return nil
		}
		if err := os.RemoveAll(path); err != nil {
			return err
		}
		if d.IsDir() {
			return filepath.SkipDir
		}
		return nil
	})
}

// cloneCache clones project's cache into u's home and the checkout's folder,
// and gives the clones to u.
func (h *Host) cloneCache(ctx context.Context, project string, u User, path string) error {
	commit := h.cachedAt(project)
	if commit == "" {
		return nil
	}
	dir := h.dir("caches", project, commit)
	for _, p := range []struct{ from, to string }{{filepath.Join(dir, "home"), u.Home}, {filepath.Join(dir, "checkout"), path}} {
		if _, err := os.Stat(p.from); err != nil {
			continue
		}
		// The trailing slash copies what is in the folder, into the one there.
		if _, err := h.sys.Run(ctx, Cmd{Argv: []string{"cp", "-c", "-R", p.from + "/", p.to}}); err != nil {
			return err
		}
		if _, err := h.sys.Run(ctx, Cmd{Argv: []string{"chown", "-R", "-h", u.Name + ":staff", p.to}}); err != nil {
			return err
		}
	}
	h.logf("cloned project %s's cache at %s for %s", project, commit, u.Name)
	return nil
}
