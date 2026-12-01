package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
)

// call runs one call and sends its reply on the session it came from.
func (d *daemon) call(s *session, m inMsg) {
	result, err := d.runCall(m.Method, m.Params)
	r := replyMsg{T: "reply", ID: m.ID, OK: err == nil}
	if err != nil {
		r.Error = err.Error()
	} else {
		r.Result = result
	}
	if err := s.sendJSON(r); err != nil {
		d.log.Printf("reply to %s: %v", m.Method, err)
	}
}

func (d *daemon) runCall(method string, raw json.RawMessage) (any, error) {
	if len(raw) == 0 || string(raw) == "null" {
		raw = json.RawMessage("{}")
	}
	switch method {
	case "checkout":
		var p checkoutParams
		if err := json.Unmarshal(raw, &p); err != nil {
			return nil, fmt.Errorf("checkout params: %w", err)
		}
		d.gitMu.Lock()
		defer d.gitMu.Unlock()
		return d.checkout(p)
	case "sync":
		var p syncParams
		if err := json.Unmarshal(raw, &p); err != nil {
			return nil, fmt.Errorf("sync params: %w", err)
		}
		d.gitMu.Lock()
		defer d.gitMu.Unlock()
		return d.sync(p)
	case "write":
		var p struct {
			Path  string     `json:"path"`
			Files []fileSpec `json:"files"`
		}
		if err := json.Unmarshal(raw, &p); err != nil {
			return nil, fmt.Errorf("write params: %w", err)
		}
		return struct{}{}, d.writeFilesAs(p.Path, p.Files)
	case "read":
		var p struct {
			Path string `json:"path"`
		}
		if err := json.Unmarshal(raw, &p); err != nil {
			return nil, fmt.Errorf("read params: %w", err)
		}
		data, missing, err := d.readFileAs(p.Path)
		if err != nil {
			return nil, err
		}
		if missing {
			return map[string]bool{"missing": true}, nil
		}
		return map[string]string{"data": base64.StdEncoding.EncodeToString(data)}, nil
	}
	return nil, fmt.Errorf("unknown method %q", method)
}

// git runs git as the command user in dir, on the command PATH (State/bin
// first, so git finds git-remote-rail and rail-sign) and with no prompts.
func (d *daemon) git(dir string, extraEnv map[string]string, args ...string) (string, error) {
	out, code, stderr, err := d.runGit(dir, extraEnv, args...)
	if err == nil && code != 0 {
		err = fmt.Errorf("git %s: %s", strings.Join(args, " "), firstNonEmpty(stderr, fmt.Sprintf("exit status %d", code)))
	}
	return out, err
}

// gitAnswer is git for the commands whose exit 1 is an answer rather than a
// failure (merge-base --is-ancestor, merge-tree): it returns the code, 0 or
// 1, and fails on any other.
func (d *daemon) gitAnswer(dir string, args ...string) (string, int, error) {
	out, code, stderr, err := d.runGit(dir, nil, args...)
	if err == nil && code > 1 {
		err = fmt.Errorf("git %s: %s", strings.Join(args, " "), firstNonEmpty(stderr, fmt.Sprintf("exit status %d", code)))
	}
	return out, code, err
}

// runGit runs git as the command user in dir, on the command PATH (State/bin
// first, so git finds git-remote-rail and rail-sign) and with no prompts. A
// nonzero exit comes back as its code and stderr, not as err.
func (d *daemon) runGit(dir string, extraEnv map[string]string, args ...string) (out string, code int, stderr string, err error) {
	env := d.cmdEnv(nil)
	env = envSet(env, "GIT_TERMINAL_PROMPT", "0")
	for k, v := range extraEnv {
		env = envSet(env, k, v)
	}
	path, _ := envGet(env, "PATH")
	gitPath, err := lookPath("git", path)
	if err != nil {
		return "", 0, "", err
	}
	cmd := exec.Command(gitPath, args...)
	cmd.Dir = dir
	cmd.Env = env
	cmd.SysProcAttr = &syscall.SysProcAttr{Credential: d.cred()}
	var stdoutBuf, stderrBuf bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdoutBuf, &stderrBuf
	err = cmd.Run()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return strings.TrimSpace(stdoutBuf.String()), exit.ExitCode(), strings.TrimSpace(stderrBuf.String()), nil
	}
	if err != nil {
		return "", 0, "", fmt.Errorf("git %s: %w", strings.Join(args, " "), err)
	}
	return strings.TrimSpace(stdoutBuf.String()), 0, "", nil
}

type checkoutParams struct {
	Path   string         `json:"path"`
	Branch string         `json:"branch"`
	Config map[string]any `json:"config"`
	Files  []fileSpec     `json:"files"`
	// A sandbox other than the engineer's follows the branch and never takes
	// the engineer's uncommitted work.
	Follow bool `json:"follow"`
	// Head is the commit Rail's branch is at. A checkout already on the disk
	// whose branch is behind it moves up to it (advance).
	Head string `json:"head"`
}

// followSpec is the commit a following sandbox's command runs against: Head,
// or the branch as Rail has it when Head is empty.
type followSpec struct {
	Path   string `json:"path"`
	Branch string `json:"branch"`
	Head   string `json:"head"`
}

const (
	railURL      = "rail::task"
	wipRef       = "refs/rail/wip"
	originGlob   = "+refs/remotes/origin/*:refs/remotes/origin/*"
	receiptsSpec = "refs/ci-receipts/*:refs/ci-receipts/*"
)

func validBranch(b string) error {
	if b == "" || strings.HasPrefix(b, "-") || strings.ContainsAny(b, " ~^:?*[\\\x00") || strings.Contains(b, "..") {
		return fmt.Errorf("bad branch %q", b)
	}
	return nil
}

func (d *daemon) checkout(p checkoutParams) (any, error) {
	if !filepath.IsAbs(p.Path) {
		return nil, fmt.Errorf("path %q must be absolute", p.Path)
	}
	if err := validBranch(p.Branch); err != nil {
		return nil, err
	}
	created := false
	if _, err := os.Stat(filepath.Join(p.Path, ".git")); errors.Is(err, fs.ErrNotExist) {
		if err := d.clone(p.Path, p.Branch, p.Follow); err != nil {
			return nil, err
		}
		created = true
	} else if err != nil {
		return nil, err
	}

	keys := make([]string, 0, len(p.Config))
	for k := range p.Config {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		v := p.Config[k]
		var s string
		switch v := v.(type) {
		case string:
			s = v
		case nil:
			continue
		default:
			b, _ := json.Marshal(v)
			s = string(b)
		}
		if _, err := d.git(p.Path, nil, "config", k, s); err != nil {
			return nil, err
		}
	}
	// Files seed a new checkout only: on a disk that already has one they may
	// have been changed since, as an agent adds to its .env.
	if created {
		if err := d.writeFilesAs(p.Path, p.Files); err != nil {
			return nil, err
		}
	}
	result := map[string]any{"created": created}
	if !created && !p.Follow && p.Head != "" {
		kept, paths, err := d.advance(p.Path, p.Branch, p.Head)
		if err != nil {
			return nil, err
		}
		if kept != "" {
			result["kept"] = kept
			result["paths"] = paths
		}
	}
	head, err := d.git(p.Path, nil, "rev-parse", "--verify", "HEAD")
	if err != nil {
		return nil, err
	}
	result["head"] = head
	return result, nil
}

// advance moves a checkout's branch up to head, the commit Rail's branch is
// at, when the branch is behind it, as Rail brings a task's branch up to the
// default branch. Uncommitted work comes along, merged as git would merge it,
// and is left uncommitted. Nothing moves when the branch has commits head
// lacks ("diverged") or the work conflicts with what head changed
// ("conflicts", in paths): the checkout keeps its work, and its next sync
// puts its branch back in Rail's repo.
func (d *daemon) advance(path, branch, head string) (kept string, paths []string, err error) {
	cur, err := d.git(path, nil, "rev-parse", "--verify", "HEAD")
	if err != nil || cur == head {
		return "", nil, err
	}
	if _, err := d.git(path, nil, "fetch", "-q", "--no-tags", "origin", originGlob, "refs/heads/"+branch); err != nil {
		return "", nil, err
	}
	if _, err := d.git(path, nil, "rev-parse", "-q", "--verify", head+"^{commit}"); err != nil {
		return "", nil, fmt.Errorf("%s is not in %s", head, railURL)
	}
	// A checkout ahead of Rail's branch has commits it has yet to sync.
	if _, code, err := d.gitAnswer(path, "merge-base", "--is-ancestor", head, cur); err != nil || code == 0 {
		return "", nil, err
	}
	if _, code, err := d.gitAnswer(path, "merge-base", "--is-ancestor", cur, head); err != nil || code == 1 {
		if err != nil {
			return "", nil, err
		}
		return "diverged", nil, nil
	}
	_, work, err := d.snapshot(path)
	if err != nil {
		return "", nil, err
	}
	out, code, err := d.gitAnswer(path, "merge-tree", "--write-tree", "--name-only", "--no-messages", "--merge-base="+cur, head, work)
	if err != nil {
		return "", nil, err
	}
	lines := strings.Split(out, "\n")
	if code == 1 {
		return "conflicts", lines[1:], nil
	}
	steps := [][]string{
		{"read-tree", "-u", "--reset", lines[0]},
		{"update-ref", "-m", "rail: up to the default branch", "HEAD", head, cur},
		{"reset", "-q"},
	}
	for _, args := range steps {
		if _, err := d.git(path, nil, args...); err != nil {
			return "", nil, err
		}
	}
	return "", nil, nil
}

// clone makes path a checkout of rail::task on branch, with any work in
// progress Rail kept for it restored, uncommitted. It is git init and fetch
// rather than git clone so that it works in a folder that isn't empty (a
// fresh volume's mount point) and with Rail's refspec from the start.
func (d *daemon) clone(path, branch string, follow bool) error {
	if err := d.prepareDir(path); err != nil {
		return err
	}
	steps := [][]string{
		{"init", "-q"},
		{"remote", "add", "origin", railURL},
		{"config", "remote.origin.fetch", originGlob},
	}
	for _, args := range steps {
		if _, err := d.git(path, nil, args...); err != nil {
			return err
		}
	}
	ls, err := d.git(path, nil, "ls-remote", "origin", "refs/heads/"+branch, wipRef)
	if err != nil {
		return err
	}
	remote := map[string]string{}
	for _, line := range strings.Split(ls, "\n") {
		if sha, ref, ok := strings.Cut(line, "\t"); ok {
			remote[ref] = sha
		}
	}
	fetch := []string{"fetch", "-q", "--no-tags", "origin", originGlob}
	head, hasHead := remote["refs/heads/"+branch]
	if hasHead {
		fetch = append(fetch, "refs/heads/"+branch)
	}
	wip, hasWip := remote[wipRef]
	hasWip = hasWip && !follow
	if hasWip {
		fetch = append(fetch, wipRef)
	}
	if _, err := d.git(path, nil, fetch...); err != nil {
		return err
	}
	if !hasHead {
		head, err = d.git(path, nil, "rev-parse", "-q", "--verify", "refs/remotes/origin/"+branch+"^{commit}")
		if err != nil {
			return fmt.Errorf("branch %s is in neither refs/heads nor refs/remotes/origin of %s", branch, railURL)
		}
	}
	if _, err := d.git(path, nil, "checkout", "-q", "-B", branch, head); err != nil {
		return err
	}
	// Only a snapshot taken on the branch's head is its work; one from an
	// earlier head would undo the commits since.
	if hasWip {
		parent, _ := d.git(path, nil, "rev-parse", "-q", "--verify", wip+"^")
		hasWip = parent == head
	}
	if hasWip {
		if _, err := d.git(path, nil, "checkout", wip, "--", "."); err != nil {
			return err
		}
		if _, err := d.git(path, nil, "reset", "-q"); err != nil {
			return err
		}
	}
	return nil
}

// prepareDir makes sure the checkout's folder exists and, when commands run
// as another user, that it belongs to them (a fresh volume's mount point is
// root's).
func (d *daemon) prepareDir(path string) error {
	c := d.cred()
	if c == nil {
		return os.MkdirAll(path, 0o755)
	}
	st, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		parent := filepath.Dir(path)
		if err := os.MkdirAll(parent, 0o755); err != nil {
			return err
		}
		if err := os.Mkdir(path, 0o755); err != nil {
			return err
		}
		return os.Chown(path, int(c.Uid), int(c.Gid))
	}
	if err != nil {
		return err
	}
	if !st.IsDir() {
		return fmt.Errorf("%s is not a folder", path)
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok && sys.Uid == 0 {
		return os.Chown(path, int(c.Uid), int(c.Gid))
	}
	return nil
}

type syncParams struct {
	Path   string `json:"path"`
	Branch string `json:"branch"`
}

const followRef = "refs/rail/follow"

// follow resets a following sandbox's checkout to the commit its next command
// is for. Ignored files, such as deps and builds, stay; everything else the
// last command left goes.
func (d *daemon) follow(f followSpec) error {
	if !filepath.IsAbs(f.Path) {
		return fmt.Errorf("path %q must be absolute", f.Path)
	}
	if err := validBranch(f.Branch); err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(f.Path, ".git")); errors.Is(err, fs.ErrNotExist) {
		if err := d.clone(f.Path, f.Branch, true); err != nil {
			return err
		}
	}
	ls, err := d.git(f.Path, nil, "ls-remote", "origin", "refs/heads/"+f.Branch, wipRef)
	if err != nil {
		return err
	}
	fetch := []string{"fetch", "-q", "--no-tags", "origin"}
	for _, line := range strings.Split(ls, "\n") {
		if _, ref, ok := strings.Cut(line, "\t"); ok {
			fetch = append(fetch, "+"+ref+":"+followRef+"/"+strings.TrimPrefix(ref, "refs/"))
		}
	}
	if len(fetch) == 4 {
		return fmt.Errorf("branch %s is not in %s", f.Branch, railURL)
	}
	if _, err := d.git(f.Path, nil, fetch...); err != nil {
		return err
	}
	target := f.Head
	if target == "" {
		target = followRef + "/heads/" + f.Branch
	}
	if _, err := d.git(f.Path, nil, "checkout", "-q", "-f", "-B", f.Branch, target); err != nil {
		return err
	}
	_, err = d.git(f.Path, nil, "clean", "-q", "-fd")
	return err
}

func (d *daemon) sync(p syncParams) (any, error) {
	if !filepath.IsAbs(p.Path) {
		return nil, fmt.Errorf("path %q must be absolute", p.Path)
	}
	if err := validBranch(p.Branch); err != nil {
		return nil, err
	}
	head, wip, err := d.snapshot(p.Path)
	if err != nil {
		return nil, err
	}

	if _, err := d.git(p.Path, nil, "push", "-q", "--force", "--no-verify", "origin",
		"HEAD:refs/heads/"+p.Branch, receiptsSpec, wip+":"+wipRef); err != nil {
		return nil, err
	}
	return map[string]string{"head": head, "wip": wip}, nil
}

// snapshot commits the checkout's working tree on HEAD: HEAD's tree with the
// working tree added over it, untracked files in and ignored ones out, built
// in an index of its own so the real one is untouched.
func (d *daemon) snapshot(path string) (head, wip string, err error) {
	head, err = d.git(path, nil, "rev-parse", "--verify", "HEAD")
	if err != nil {
		return "", "", err
	}
	gitDir, err := d.git(path, nil, "rev-parse", "--absolute-git-dir")
	if err != nil {
		return "", "", err
	}
	index := filepath.Join(gitDir, "rail-wip-index")
	defer os.Remove(index)
	_ = os.Remove(index)
	idx := map[string]string{"GIT_INDEX_FILE": index}
	if _, err := d.git(path, idx, "read-tree", "HEAD"); err != nil {
		return "", "", err
	}
	if _, err := d.git(path, idx, "add", "-A"); err != nil {
		return "", "", err
	}
	tree, err := d.git(path, idx, "write-tree")
	if err != nil {
		return "", "", err
	}
	var ident map[string]string
	if email, _ := d.git(path, nil, "config", "user.email"); email == "" {
		ident = map[string]string{
			"GIT_AUTHOR_NAME": "Rail", "GIT_AUTHOR_EMAIL": "rail@localhost",
			"GIT_COMMITTER_NAME": "Rail", "GIT_COMMITTER_EMAIL": "rail@localhost",
		}
	}
	wip, err = d.git(path, ident, "commit-tree", "--no-gpg-sign", "-p", "HEAD", "-m", "Rail: uncommitted work", tree)
	if err != nil {
		return "", "", err
	}
	return head, wip, nil
}
