package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func gitT(t *testing.T, dir string, args ...string) string {
	t.Helper()
	return gitEnvT(t, dir, nil, args...)
}

func gitEnvT(t *testing.T, dir string, env []string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=Seed", "GIT_AUTHOR_EMAIL=seed@example.com",
		"GIT_COMMITTER_NAME=Seed", "GIT_COMMITTER_EMAIL=seed@example.com")
	cmd.Env = append(cmd.Env, env...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, out)
	}
	return strings.TrimSpace(string(out))
}

func writeT(t *testing.T, path, data string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
}

func readT(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// seedTaskRepo makes Rail's bare task repo: the task's branch "feature" and
// origin's main, as Rail would have fetched it.
func seedTaskRepo(t *testing.T) (bare, head string) {
	t.Helper()
	seed := t.TempDir()
	gitT(t, seed, "init", "-q")
	writeT(t, filepath.Join(seed, "a.txt"), "one\n")
	writeT(t, filepath.Join(seed, ".gitignore"), "*.log\n")
	gitT(t, seed, "add", ".")
	gitT(t, seed, "commit", "-q", "-m", "init")
	bare = filepath.Join(t.TempDir(), "task.git")
	gitT(t, "", "init", "-q", "--bare", bare)
	gitT(t, seed, "push", "-q", bare, "HEAD:refs/heads/feature", "HEAD:refs/remotes/origin/main")
	return bare, gitT(t, seed, "rev-parse", "HEAD")
}

func TestCheckoutAndSync(t *testing.T) {
	r := newFakeRail(t)
	bare, seedHead := seedTaskRepo(t)
	r.bare = bare
	startDaemon(t, r, "")
	fc := r.next(t)

	work := filepath.Join(t.TempDir(), "task")
	config := map[string]any{"user.name": "Owner", "user.email": "owner@example.com"}
	res := fc.callOK(t, "checkout", map[string]any{
		"path": work, "branch": "feature", "config": config,
		"files": []any{map[string]any{"path": ".rail/brief.md", "data": b64("the brief")}},
	})
	if res["created"] != true {
		t.Fatalf("checkout %v", res)
	}
	if got := gitT(t, work, "rev-parse", "HEAD"); got != seedHead {
		t.Fatalf("HEAD %s, want %s", got, seedHead)
	}
	if got := gitT(t, work, "symbolic-ref", "--short", "HEAD"); got != "feature" {
		t.Fatalf("branch %s", got)
	}
	if got := gitT(t, work, "rev-parse", "refs/remotes/origin/main"); got != seedHead {
		t.Fatalf("origin/main %s", got)
	}
	if got := gitT(t, work, "config", "remote.origin.url"); got != "rail::task" {
		t.Fatalf("origin %s", got)
	}
	if got := gitT(t, work, "config", "--get-all", "remote.origin.fetch"); got != "+refs/remotes/origin/*:refs/remotes/origin/*" {
		t.Fatalf("refspec %s", got)
	}
	if got := gitT(t, work, "config", "user.email"); got != "owner@example.com" {
		t.Fatalf("user.email %s", got)
	}
	if got := readT(t, filepath.Join(work, ".rail/brief.md")); got != "the brief" {
		t.Fatalf("brief %q", got)
	}

	// Work: a commit, then uncommitted changes, an untracked file, an ignored
	// file and a CI receipt.
	writeT(t, filepath.Join(work, "b.txt"), "committed\n")
	gitT(t, work, "add", "b.txt")
	gitT(t, work, "commit", "-q", "-m", "b")
	head := gitT(t, work, "rev-parse", "HEAD")
	writeT(t, filepath.Join(work, "a.txt"), "one\ntwo\n")
	writeT(t, filepath.Join(work, "new.txt"), "untracked\n")
	writeT(t, filepath.Join(work, "debug.log"), "ignored\n")
	gitT(t, work, "update-ref", "refs/ci-receipts/"+head, head)
	statusBefore := gitT(t, work, "status", "--porcelain")

	res = fc.callOK(t, "sync", map[string]any{"path": work, "branch": "feature"})
	if res["head"] != head {
		t.Fatalf("sync head %v, want %s", res["head"], head)
	}
	wip, _ := res["wip"].(string)
	if got := gitT(t, bare, "rev-parse", "refs/heads/feature"); got != head {
		t.Fatalf("pushed branch %s", got)
	}
	if got := gitT(t, bare, "rev-parse", "refs/rail/wip"); got != wip {
		t.Fatalf("pushed wip %s, want %s", got, wip)
	}
	if got := gitT(t, bare, "rev-parse", "refs/ci-receipts/"+head); got != head {
		t.Fatalf("receipt %s", got)
	}
	if got := gitT(t, bare, "rev-parse", wip+"^"); got != head {
		t.Fatalf("wip parent %s", got)
	}
	files := gitT(t, bare, "ls-tree", "-r", "--name-only", wip)
	if !strings.Contains(files, "new.txt") || strings.Contains(files, "debug.log") || !strings.Contains(files, "b.txt") {
		t.Fatalf("wip files:\n%s", files)
	}
	if got := gitT(t, bare, "show", wip+":a.txt"); got != "one\ntwo" {
		t.Fatalf("wip a.txt %q", got)
	}
	if got := gitT(t, work, "status", "--porcelain"); got != statusBefore {
		t.Fatalf("sync touched the index:\n%s\nwas\n%s", got, statusBefore)
	}

	// Again on the same folder: no clone, config still applied, and the files
	// left as they were changed.
	writeT(t, filepath.Join(work, ".rail/brief.md"), "changed")
	config["user.name"] = "Owner Two"
	res = fc.callOK(t, "checkout", map[string]any{
		"path": work, "branch": "feature", "config": config,
		"files": []any{map[string]any{"path": ".rail/brief.md", "data": b64("the brief")}},
	})
	if res["created"] != false {
		t.Fatalf("second checkout %v", res)
	}
	if got := gitT(t, work, "config", "user.name"); got != "Owner Two" {
		t.Fatalf("user.name %s", got)
	}
	if got := readT(t, filepath.Join(work, ".rail/brief.md")); got != "changed" {
		t.Fatalf("second checkout rewrote a file: %q", got)
	}
	if got := readT(t, filepath.Join(work, "a.txt")); got != "one\ntwo\n" {
		t.Fatalf("second checkout changed the work: %q", got)
	}

	// A fresh disk gets the branch with the work restored, uncommitted.
	work2 := filepath.Join(t.TempDir(), "task")
	res = fc.callOK(t, "checkout", map[string]any{"path": work2, "branch": "feature", "config": config})
	if res["created"] != true {
		t.Fatalf("fresh checkout %v", res)
	}
	if got := gitT(t, work2, "rev-parse", "HEAD"); got != head {
		t.Fatalf("fresh HEAD %s, want %s", got, head)
	}
	if got := readT(t, filepath.Join(work2, "a.txt")); got != "one\ntwo\n" {
		t.Fatalf("restored a.txt %q", got)
	}
	if got := readT(t, filepath.Join(work2, "new.txt")); got != "untracked\n" {
		t.Fatalf("restored new.txt %q", got)
	}
	// .rail/ came with checkout's files, untracked, so it is part of the work.
	if got := gitT(t, work2, "status", "--porcelain"); got != "M a.txt\n?? .rail/\n?? new.txt" {
		t.Fatalf("restored status:\n%s", got)
	}

	// A sync with no receipts to push works too.
	res = fc.callOK(t, "sync", map[string]any{"path": work2, "branch": "feature"})
	if res["head"] != head {
		t.Fatalf("second sync %v", res)
	}
}

// TestCheckoutAdvance: a checkout already on the disk whose branch is behind
// the head Rail names moves up to it, carrying its uncommitted work, unless
// the branch has commits of its own or the work conflicts.
func TestCheckoutAdvance(t *testing.T) {
	r := newFakeRail(t)
	bare, _ := seedTaskRepo(t)
	r.bare = bare
	startDaemon(t, r, "")
	fc := r.next(t)
	work := filepath.Join(t.TempDir(), "task")
	params := map[string]any{"path": work, "branch": "feature", "config": map[string]any{"user.email": "owner@example.com"}}
	fc.callOK(t, "checkout", params)

	// The default branch moves on in Rail's repo, as a fix merged after the
	// task started.
	upstream := t.TempDir()
	gitT(t, upstream, "init", "-q")
	gitT(t, upstream, "fetch", "-q", bare, "refs/remotes/origin/main:refs/heads/main")
	gitT(t, upstream, "checkout", "-q", "main")
	moveMain := func(file, data, msg string) string {
		writeT(t, filepath.Join(upstream, file), data)
		gitT(t, upstream, "commit", "-q", "-am", msg)
		gitT(t, upstream, "push", "-q", bare, "main:refs/remotes/origin/main")
		return gitT(t, upstream, "rev-parse", "HEAD")
	}
	writeT(t, filepath.Join(upstream, "c.txt"), "fixed\n")
	gitT(t, upstream, "add", "c.txt")
	fixed := moveMain("a.txt", "zero\none\n", "the fix")

	// Uncommitted work: an edit main's change merges with, an untracked file
	// and an ignored one.
	writeT(t, filepath.Join(work, "a.txt"), "one\ntwo\n")
	writeT(t, filepath.Join(work, "new.txt"), "untracked\n")
	writeT(t, filepath.Join(work, "debug.log"), "ignored\n")

	params["head"] = fixed
	res := fc.callOK(t, "checkout", params)
	if res["head"] != fixed || res["kept"] != nil {
		t.Fatalf("advance %v, want head %s", res, fixed)
	}
	if got := gitT(t, work, "rev-parse", "refs/heads/feature"); got != fixed {
		t.Fatalf("branch %s, want %s", got, fixed)
	}
	if got := readT(t, filepath.Join(work, "a.txt")); got != "zero\none\ntwo\n" {
		t.Fatalf("a.txt %q", got)
	}
	if got := readT(t, filepath.Join(work, "c.txt")); got != "fixed\n" {
		t.Fatalf("c.txt %q", got)
	}
	if got := readT(t, filepath.Join(work, "debug.log")); got != "ignored\n" {
		t.Fatalf("debug.log %q", got)
	}
	if got := gitT(t, work, "status", "--porcelain"); got != "M a.txt\n?? new.txt" {
		t.Fatalf("status after advance:\n%s", got)
	}
	// Its sync takes the new branch to Rail rather than the old.
	fc.callOK(t, "sync", map[string]any{"path": work, "branch": "feature"})
	if got := gitT(t, bare, "rev-parse", "refs/heads/feature"); got != fixed {
		t.Fatalf("synced branch %s, want %s", got, fixed)
	}

	// Work that conflicts with the next change keeps the checkout where it is.
	params["head"] = moveMain("a.txt", "zero\nONE\n", "a clash")
	res = fc.callOK(t, "checkout", params)
	if res["kept"] != "conflicts" || res["head"] != fixed {
		t.Fatalf("conflicting advance %v", res)
	}
	if paths, _ := res["paths"].([]any); len(paths) != 1 || paths[0] != "a.txt" {
		t.Fatalf("conflicting paths %v", res["paths"])
	}
	if got := readT(t, filepath.Join(work, "a.txt")); got != "zero\none\ntwo\n" {
		t.Fatalf("a.txt after a conflict %q", got)
	}

	// A branch with a commit of its own is never moved, whatever its work.
	gitT(t, work, "checkout", "-q", "--", "a.txt")
	writeT(t, filepath.Join(work, "b.txt"), "mine\n")
	gitT(t, work, "add", "b.txt")
	gitT(t, work, "commit", "-q", "--no-gpg-sign", "-m", "mine")
	mine := gitT(t, work, "rev-parse", "HEAD")
	res = fc.callOK(t, "checkout", params)
	if res["kept"] != "diverged" || res["head"] != mine {
		t.Fatalf("diverged advance %v", res)
	}

	// Nor is one ahead of the head named, nor a following sandbox's.
	for _, p := range []map[string]any{
		{"path": work, "branch": "feature", "head": fixed},
		{"path": work, "branch": "feature", "head": params["head"], "follow": true},
	} {
		if res := fc.callOK(t, "checkout", p); res["kept"] != nil || res["head"] != mine {
			t.Fatalf("checkout %v: %v", p, res)
		}
	}

	// A fresh disk restores no snapshot taken on an earlier head than the
	// branch's, which would undo the commits since.
	clash, _ := params["head"].(string)
	gitT(t, bare, "update-ref", "refs/heads/feature", clash)
	fresh := filepath.Join(t.TempDir(), "task")
	fc.callOK(t, "checkout", map[string]any{"path": fresh, "branch": "feature"})
	if got := readT(t, filepath.Join(fresh, "a.txt")); got != "zero\nONE\n" {
		t.Fatalf("fresh a.txt %q", got)
	}
	if got := gitT(t, fresh, "status", "--porcelain"); got != "" {
		t.Fatalf("fresh status:\n%s", got)
	}
}

func TestCheckoutMissingBranch(t *testing.T) {
	r := newFakeRail(t)
	r.bare, _ = seedTaskRepo(t)
	startDaemon(t, r, "")
	fc := r.next(t)
	m := fc.call(t, "checkout", map[string]any{"path": filepath.Join(t.TempDir(), "x"), "branch": "nope"})
	if m["ok"] != false || !strings.Contains(m.str("error"), "nope") {
		t.Fatalf("reply %v", m)
	}
	// It may come from refs/remotes/origin when Rail has no refs/heads yet.
	res := fc.callOK(t, "checkout", map[string]any{"path": filepath.Join(t.TempDir(), "y"), "branch": "main"})
	if res["created"] != true {
		t.Fatalf("checkout main %v", res)
	}
}

func TestSignedCommit(t *testing.T) {
	r := newFakeRail(t)
	r.bare, _ = seedTaskRepo(t)
	keyDir := t.TempDir()
	r.key = filepath.Join(keyDir, "owner")
	if out, err := exec.Command("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "owner", "-f", r.key).CombinedOutput(); err != nil {
		t.Fatalf("ssh-keygen: %v %s", err, out)
	}
	pub := strings.TrimSpace(readT(t, r.key+".pub"))
	td := startDaemon(t, r, "")
	fc := r.next(t)

	work := filepath.Join(t.TempDir(), "task")
	fc.callOK(t, "checkout", map[string]any{"path": work, "branch": "feature", "config": map[string]any{
		"user.name": "Owner", "user.email": "owner@example.com",
		"gpg.format": "ssh", "gpg.ssh.program": "rail-sign",
		"user.signingkey": "key::" + pub, "commit.gpgsign": "true",
	}})

	fc.send(msg{"t": "exec", "id": 1, "ch": 1, "argv": []string{"git", "commit", "-q", "--allow-empty", "-m", "signed"}, "cwd": work})
	res := fc.collect(t, 1, collectOpts{})
	if res.exit.num("code") != 0 {
		t.Fatalf("git commit: exit %v\n%s%s", res.exit, res.out, res.err)
	}
	if raw := gitT(t, work, "cat-file", "commit", "HEAD"); !strings.Contains(raw, "gpgsig -----BEGIN SSH SIGNATURE-----") {
		t.Fatalf("commit is not signed:\n%s", raw)
	}

	// Verify with the repo's own gpg.ssh.program, rail-sign, which hands
	// verification to ssh-keygen.
	allowed := filepath.Join(keyDir, "allowed_signers")
	writeT(t, allowed, "owner@example.com "+pub+"\n")
	env := []string{
		"PATH=" + filepath.Join(td.state, "bin") + string(os.PathListSeparator) + os.Getenv("PATH"),
		"RAIL_RUNNER_STATE=" + td.state,
	}
	gitEnvT(t, work, env, "-c", "gpg.ssh.allowedSignersFile="+allowed, "verify-commit", "HEAD")

	// Another key's allowed signers don't verify it.
	other := filepath.Join(keyDir, "other")
	exec.Command("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", other).Run()
	writeT(t, allowed, "owner@example.com "+strings.TrimSpace(readT(t, other+".pub"))+"\n")
	cmd := exec.Command("git", "-c", "gpg.ssh.allowedSignersFile="+allowed, "verify-commit", "HEAD")
	cmd.Dir = work
	cmd.Env = append(os.Environ(), env...)
	if out, err := cmd.CombinedOutput(); err == nil {
		t.Fatalf("verified with the wrong key:\n%s", out)
	}
}

func TestFollowingSandbox(t *testing.T) {
	r := newFakeRail(t)
	bare, seedHead := seedTaskRepo(t)
	r.bare = bare
	startDaemon(t, r, "")
	fc := r.next(t)

	// The engineer's sandbox: a commit and uncommitted work, synced.
	work := filepath.Join(t.TempDir(), "engineer")
	fc.callOK(t, "checkout", map[string]any{"path": work, "branch": "feature"})
	writeT(t, filepath.Join(work, "b.txt"), "committed\n")
	gitT(t, work, "add", "b.txt")
	gitT(t, work, "commit", "-q", "-m", "b")
	head := gitT(t, work, "rev-parse", "HEAD")
	writeT(t, filepath.Join(work, "a.txt"), "uncommitted\n")
	res := fc.callOK(t, "sync", map[string]any{"path": work, "branch": "feature"})
	wip, _ := res["wip"].(string)

	// A following sandbox takes the branch without the engineer's work.
	follow := filepath.Join(t.TempDir(), "follower")
	fc.callOK(t, "checkout", map[string]any{"path": follow, "branch": "feature", "follow": true})
	if got := readT(t, filepath.Join(follow, "a.txt")); got != "one\n" {
		t.Fatalf("follower took the engineer's work: %q", got)
	}

	// Each command first resets to the commit it is for, keeping ignored files.
	writeT(t, filepath.Join(follow, "stray.txt"), "left by the last command\n")
	writeT(t, filepath.Join(follow, "build.log"), "ignored\n")
	writeT(t, filepath.Join(follow, "b.txt"), "changed\n")
	fc.send(msg{
		"t": "exec", "id": 201, "ch": 1, "argv": []string{"sh", "-c", "git rev-parse HEAD; cat a.txt"}, "cwd": follow,
		"checkout": map[string]any{"path": follow, "branch": "feature", "head": seedHead},
	})
	out := fc.collect(t, 1, collectOpts{})
	if string(out.out) != seedHead+"\none\n" || out.exit.num("code") != 0 {
		t.Fatalf("at head: out %q err %q", out.out, out.err)
	}
	if _, err := os.Stat(filepath.Join(follow, "stray.txt")); err == nil {
		t.Fatal("stray.txt survived the reset")
	}
	if got := readT(t, filepath.Join(follow, "build.log")); got != "ignored\n" {
		t.Fatalf("build.log %q", got)
	}

	// With no head, the branch as Rail has it; a wip commit brings the engineer's tree.
	fc.send(msg{"t": "exec", "id": 202, "ch": 3, "argv": []string{"git", "rev-parse", "HEAD"}, "cwd": follow,
		"checkout": map[string]any{"path": follow, "branch": "feature"}})
	if out = fc.collect(t, 3, collectOpts{}); string(out.out) != head+"\n" {
		t.Fatalf("branch tip: out %q err %q", out.out, out.err)
	}
	fc.send(msg{"t": "exec", "id": 203, "ch": 5, "argv": []string{"cat", "a.txt"}, "cwd": follow,
		"checkout": map[string]any{"path": follow, "branch": "feature", "head": wip}})
	if out = fc.collect(t, 5, collectOpts{}); string(out.out) != "uncommitted\n" {
		t.Fatalf("wip: out %q err %q", out.out, out.err)
	}

	// A fresh disk is cloned first; a branch Rail lacks never starts the command.
	fresh := filepath.Join(t.TempDir(), "fresh")
	fc.send(msg{"t": "exec", "id": 204, "ch": 7, "argv": []string{"cat", "b.txt"}, "cwd": fresh,
		"checkout": map[string]any{"path": fresh, "branch": "feature"}})
	if out = fc.collect(t, 7, collectOpts{}); string(out.out) != "committed\n" {
		t.Fatalf("fresh: out %q err %q", out.out, out.err)
	}
	for id, spec := range map[int]map[string]any{
		205: {"path": follow, "branch": "nope"},
		206: {"path": "relative", "branch": "feature"},
		207: {"path": follow, "branch": "-x"},
		208: {"path": follow, "branch": "feature", "head": "0000000000000000000000000000000000000000"},
	} {
		ch := uint32(id)*2 + 1
		fc.send(msg{"t": "exec", "id": id, "ch": ch, "argv": []string{"true"}, "cwd": follow, "checkout": spec})
		if out = fc.collect(t, ch, collectOpts{}); out.exit.num("code") != 127 {
			t.Fatalf("%v: exit %v", spec, out.exit)
		}
	}
}

// TestSeededCheckout: with a seed checkout (the image's /workspace), a fresh
// checkout borrows the seed's objects, so only what the seed lacks comes over
// the socket, then stands alone, with the seed's ignored folders copied in.
func TestSeededCheckout(t *testing.T) {
	seed := t.TempDir()
	gitT(t, seed, "init", "-q", "-b", "main")
	writeT(t, filepath.Join(seed, ".gitignore"), "deps/\n_build/\nnode_modules/\n*.log\nlocal.cfg\n")
	writeT(t, filepath.Join(seed, "a.txt"), "one\n")
	writeT(t, filepath.Join(seed, "assets", "app.js"), "app\n")
	if err := os.WriteFile(filepath.Join(seed, "big.bin"), randomBytes(t, 2<<20), 0o644); err != nil {
		t.Fatal(err)
	}
	gitT(t, seed, "add", ".")
	gitT(t, seed, "commit", "-q", "-m", "main")
	big := gitT(t, seed, "rev-parse", "HEAD:big.bin")
	// What the image built: ignored, so never in Rail's repo.
	writeT(t, filepath.Join(seed, "deps", "dep", "mix.exs"), "dep\n")
	writeT(t, filepath.Join(seed, "deps", "dep", "bin", "tool"), "#!/bin/sh\n")
	os.Chmod(filepath.Join(seed, "deps", "dep", "bin", "tool"), 0o755)
	if err := os.Symlink("dep", filepath.Join(seed, "deps", "link")); err != nil {
		t.Fatal(err)
	}
	writeT(t, filepath.Join(seed, "_build", "dev", "x.beam"), "beam\n")
	writeT(t, filepath.Join(seed, "assets", "node_modules", "pkg", "index.js"), "pkg\n")
	writeT(t, filepath.Join(seed, "build.log"), "log\n")
	writeT(t, filepath.Join(seed, "local.cfg"), "the seed's\n")

	// Rail's repo: main as origin's, and the task's branch a commit on, which
	// tracks a path the seed ignores.
	bare := filepath.Join(t.TempDir(), "task.git")
	gitT(t, "", "init", "-q", "--bare", bare)
	gitT(t, seed, "push", "-q", bare, "HEAD:refs/remotes/origin/main")
	branch := t.TempDir()
	gitT(t, branch, "init", "-q")
	gitT(t, branch, "fetch", "-q", bare, "refs/remotes/origin/main")
	gitT(t, branch, "checkout", "-q", "FETCH_HEAD")
	writeT(t, filepath.Join(branch, "feature.txt"), "feature\n")
	writeT(t, filepath.Join(branch, "local.cfg"), "the branch's\n")
	gitT(t, branch, "add", "-f", "feature.txt", "local.cfg")
	gitT(t, branch, "commit", "-q", "-m", "feature")
	gitT(t, branch, "push", "-q", bare, "HEAD:refs/heads/feature")
	head := gitT(t, branch, "rev-parse", "HEAD")

	r := newFakeRail(t)
	r.bare = bare
	checkout := func(seed string) (work string, fetched int64) {
		t.Helper()
		td := startDaemon(t, r, "", func(c *config) { c.Seed = seed })
		defer td.stop()
		fc := r.next(t)
		work = filepath.Join(t.TempDir(), "task")
		before := r.gitSent.Load()
		res := fc.callOK(t, "checkout", map[string]any{"path": work, "branch": "feature"})
		if res["created"] != true || res["head"] != head {
			t.Fatalf("checkout %v, want head %s", res, head)
		}
		return work, r.gitSent.Load() - before
	}

	// A seed that isn't a git checkout is no seed: everything comes over.
	plain, plainBytes := checkout(t.TempDir())
	if plainBytes < 2<<20 {
		t.Fatalf("an unseeded clone fetched %d bytes", plainBytes)
	}
	if _, err := os.Stat(filepath.Join(plain, "deps")); err == nil {
		t.Fatal("deps without a seed")
	}

	work, seededBytes := checkout(seed)
	if seededBytes > plainBytes/8 {
		t.Fatalf("a seeded clone fetched %d bytes, an unseeded one %d", seededBytes, plainBytes)
	}
	// Dissociated: the checkout has every object itself.
	if _, err := os.Stat(filepath.Join(work, ".git", "objects", "info", "alternates")); !os.IsNotExist(err) {
		t.Fatalf("alternates left: %v", err)
	}
	gitT(t, work, "cat-file", "-e", big)
	gitT(t, work, "fsck", "--no-dangling", "--connectivity-only")
	if got := gitT(t, work, "symbolic-ref", "--short", "HEAD"); got != "feature" {
		t.Fatalf("branch %s", got)
	}

	// The seed's ignored paths, copied as cp -a would, but none the checkout has.
	for path, want := range map[string]string{
		"deps/dep/mix.exs":                 "dep\n",
		"deps/link/mix.exs":                "dep\n",
		"_build/dev/x.beam":                "beam\n",
		"assets/node_modules/pkg/index.js": "pkg\n",
		"build.log":                        "log\n",
		"local.cfg":                        "the branch's\n",
	} {
		if got := readT(t, filepath.Join(work, path)); got != want {
			t.Errorf("%s: %q, want %q", path, got, want)
		}
	}
	if target, err := os.Readlink(filepath.Join(work, "deps", "link")); err != nil || target != "dep" {
		t.Errorf("deps/link -> %q, %v", target, err)
	}
	if st, err := os.Stat(filepath.Join(work, "deps", "dep", "bin", "tool")); err != nil || st.Mode().Perm() != 0o755 {
		t.Errorf("tool: %v %v", st, err)
	}
	if got := gitT(t, work, "status", "--porcelain"); got != "" {
		t.Fatalf("status:\n%s", got)
	}
	entries, _ := os.ReadDir(work)
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".rail-seed") {
			t.Errorf("left %s", e.Name())
		}
	}
}
