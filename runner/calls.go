package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

func (d *daemon) call(s *session, m inMsg) {
	result, err := d.runCall(m.Method, m.Params)
	r := replyMsg{T: "reply", ID: m.ID, OK: err == nil}
	if err != nil {
		r.Error = truncate(err.Error(), maxErrorText)
	} else {
		r.Result = result
	}
	err = s.sendJSON(r)
	if errors.Is(err, errControlTooLarge) {

		err = s.sendJSON(replyMsg{T: "reply", ID: m.ID, Error: "the reply is over the 1 MiB limit for a control message"})
	}
	if err != nil {
		d.log.Printf("reply to %s: %v", truncate(m.Method, 100), err)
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
	}
	return nil, fmt.Errorf("unknown method %q", truncate(method, 100))
}

func (d *daemon) git(dir string, extraEnv map[string]string, args ...string) (string, error) {
	out, code, stderr, err := d.runGit(dir, extraEnv, args...)
	if err == nil && code != 0 {
		err = fmt.Errorf("git %s: %s", strings.Join(args, " "), firstNonEmpty(stderr, fmt.Sprintf("exit status %d", code)))
	}
	return out, err
}

func (d *daemon) gitAnswer(dir string, args ...string) (string, int, error) {
	out, code, stderr, err := d.runGit(dir, nil, args...)
	if err == nil && code > 1 {
		err = fmt.Errorf("git %s: %s", strings.Join(args, " "), firstNonEmpty(stderr, fmt.Sprintf("exit status %d", code)))
	}
	return out, code, err
}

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

	Follow bool `json:"follow"`

	Head string `json:"head"`
}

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

	if created {
		if err := writeFiles(p.Path, p.Files); err != nil {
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

func (d *daemon) clone(path, branch string, follow bool) error {
	if err := os.MkdirAll(path, 0o755); err != nil {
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
	seed, seedObjects := d.seedCheckout()
	alternates := filepath.Join(path, ".git", "objects", "info", "alternates")
	if seed != "" {

		if err := os.WriteFile(alternates, []byte(seedObjects+"\n"), 0o644); err != nil {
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
	if seed != "" {

		if _, err := d.git(path, nil, "repack", "-a", "-d", "-q"); err != nil {
			return err
		}
		if err := os.Remove(alternates); err != nil {
			return err
		}
		d.copySeedIgnored(seed, path)
	}
	return nil
}

func (d *daemon) seedCheckout() (seed, objects string) {
	seed = d.cfg.Seed
	if seed == "" {
		return "", ""
	}
	if !filepath.IsAbs(seed) {
		d.log.Printf("seed checkout %q: not an absolute path; cloning without it", seed)
		return "", ""
	}
	if _, err := os.Stat(filepath.Join(seed, ".git")); err != nil {
		d.log.Printf("seed checkout %s: not a git checkout; cloning without it", seed)
		return "", ""
	}
	common, err := d.git(seed, nil, "-c", "safe.directory="+seed, "rev-parse", "--path-format=absolute", "--git-common-dir")
	if err != nil {
		d.log.Printf("seed checkout %s: %v; cloning without it", seed, err)
		return "", ""
	}
	objects = filepath.Join(common, "objects")
	if st, err := os.Stat(objects); err != nil || !st.IsDir() {
		d.log.Printf("seed checkout %s: no objects folder; cloning without it", seed)
		return "", ""
	}
	return seed, objects
}

func (d *daemon) copySeedIgnored(seed, path string) {
	out, err := d.git(seed, nil, "-c", "safe.directory="+seed, "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory")
	if err != nil {
		d.log.Printf("seed checkout %s: %v", seed, err)
		return
	}
	for _, rel := range strings.Split(out, "\x00") {
		rel = strings.TrimSuffix(rel, "/")
		if rel == "" || !filepath.IsLocal(rel) {
			continue
		}
		dst := filepath.Join(path, rel)
		if _, err := os.Lstat(dst); err == nil {
			continue
		}

		if st, err := os.Stat(filepath.Dir(dst)); err != nil || !st.IsDir() {
			continue
		}

		tmp := dst + ".rail-seed"
		_ = os.RemoveAll(tmp)
		if b, err := exec.Command("cp", "-a", filepath.Join(seed, rel), tmp).CombinedOutput(); err != nil {
			d.log.Printf("copying %s from the seed checkout: %v: %s", rel, err, strings.TrimSpace(string(b)))
			_ = os.RemoveAll(tmp)
			continue
		}
		if err := os.Rename(tmp, dst); err != nil {
			d.log.Printf("copying %s from the seed checkout: %v", rel, err)
			_ = os.RemoveAll(tmp)
		}
	}
}

type syncParams struct {
	Path   string `json:"path"`
	Branch string `json:"branch"`
}

const followRef = "refs/rail/follow"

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
	_ = os.Remove(index + ".lock")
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
	ident := map[string]string{}
	if name, _ := d.git(path, nil, "config", "user.name"); name == "" {
		ident["GIT_AUTHOR_NAME"], ident["GIT_COMMITTER_NAME"] = "Rail", "Rail"
	}
	if email, _ := d.git(path, nil, "config", "user.email"); email == "" {
		ident["GIT_AUTHOR_EMAIL"], ident["GIT_COMMITTER_EMAIL"] = "rail@localhost", "rail@localhost"
	}
	wip, err = d.git(path, ident, "commit-tree", "--no-gpg-sign", "-p", "HEAD", "-m", "Rail: uncommitted work", tree)
	if err != nil {
		return "", "", err
	}
	return head, wip, nil
}
