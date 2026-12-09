package main

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func (e *testEnv) create(t *testing.T, id string) createResult {
	t.Helper()
	res, err := e.h.create(context.Background(), createParams{Sandbox: id, Path: filepath.Join(e.srv, id, "repo"),
		Scratch: filepath.Join(e.srv, "scratch", id), Project: "prj_1"})
	if err != nil {
		t.Fatal(err)
	}
	return res.(createResult)
}

func principals(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(principalsDir, name))
	if err != nil {
		return ""
	}
	return string(data)
}

func TestCreateStopDelete(t *testing.T) {
	env := newTestHost(t, nil)
	res := env.create(t, "sbx_1")
	if res.User != "rail700" || res.Home != filepath.Join(homesDir, "rail700") {
		t.Fatalf("%+v", res)
	}
	repo := filepath.Join(env.srv, "sbx_1", "repo")
	if st, err := os.Stat(repo); err != nil || st.Mode().Perm() != 0o700 {
		t.Fatal(st, err)
	}
	if !slices.Contains(env.owns, repo+" 700:20") {
		t.Fatal(env.owns)
	}

	if principals(t, "rail700") != "rail700\n" || !env.sys.inGroup("rail700") {
		t.Fatal(principals(t, "rail700"), env.sys.inGroup("rail700"))
	}
	if st, _ := os.Stat(filepath.Join(principalsDir, "rail700")); st.Mode().Perm() != 0o644 ||
		!slices.Contains(env.owns, filepath.Join(principalsDir, "rail700.new")+" 0:0") {
		t.Fatal(st.Mode(), env.owns)
	}
	if st, _ := os.Stat(principalsDir); st.Mode().Perm() != 0o755 {
		t.Fatal(st.Mode())
	}
	var saved state
	data, _ := os.ReadFile(env.h.dir("state.json"))
	json.Unmarshal(data, &saved)
	if !saved.Sandboxes["sbx_1"].Active {
		t.Fatalf("state: %s", data)
	}
	if h := env.h.hello(context.Background()); len(h.Sandboxes) != 1 || h.Sandboxes[0].State != "running" {
		t.Fatalf("%+v", h)
	}
	env.h.bg.Wait()
	if env.h.st.Ready == nil || env.h.st.Ready.UID != 701 {
		t.Fatalf("no ready user: %+v", env.h.st.Ready)
	}

	if _, err := env.h.stop(context.Background(), stopParams{Sandbox: "sbx_1", GraceMs: 100}); err != nil {
		t.Fatal(err)
	}
	if len(env.sys.ran("pkill -TERM -u 700")) != 1 || principals(t, "rail700") == "" {
		t.Fatal(env.sys.calls)
	}
	if h := env.h.hello(context.Background()); h.Sandboxes[0].State != "stopped" {
		t.Fatalf("%+v", h)
	}

	os.Remove(filepath.Join(principalsDir, "rail700"))
	if again := env.create(t, "sbx_1"); again != res {
		t.Fatal(again)
	}
	if !env.h.st.Sandboxes["sbx_1"].Active || principals(t, "rail700") != "rail700\n" {
		t.Fatal("not active again")
	}

	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(repo); !os.IsNotExist(err) {
		t.Fatal("checkout still there")
	}
	if len(env.h.st.Sandboxes) != 0 || len(env.sys.ran("dscl . -delete /Users/rail700")) != 1 {
		t.Fatal(env.h.st.Sandboxes)
	}
	if _, err := os.Stat(filepath.Join(principalsDir, "rail700")); !os.IsNotExist(err) || env.sys.inGroup("rail700") {
		t.Fatal("principals or group membership kept", err)
	}

	if _, err := env.h.stop(context.Background(), stopParams{Sandbox: "sbx_1"}); err != nil {
		t.Fatal(err)
	}
	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err != nil {
		t.Fatal(err)
	}
}

func TestCreatePrincipalsFails(t *testing.T) {
	env := newTestHost(t, nil)
	env.create(t, "sbx_1")

	os.RemoveAll(principalsDir)
	os.WriteFile(principalsDir, nil, 0o644)
	if _, err := env.h.create(context.Background(), createParams{Sandbox: "sbx_1", Path: filepath.Join(env.srv, "a")}); err == nil ||
		!strings.Contains(err.Error(), "rail700's principals") {
		t.Fatal(err)
	}
	if _, err := env.h.create(context.Background(), createParams{Sandbox: "sbx_2", Path: filepath.Join(env.srv, "b")}); err == nil {
		t.Fatal("made a sandbox without its principals")
	}

	if env.h.st.Sandboxes["sbx_2"] != nil || len(env.sys.ran("dscl . -delete /Users/rail701")) != 1 {
		t.Fatal("kept a sandbox it couldn't make")
	}
}

func TestCreateWritesShellEnv(t *testing.T) {
	env := newTestHost(t, nil)
	var got string
	var dir string
	env.sys.setHook(func(c Cmd, inner []string, d string) ([]byte, error, bool) {
		if len(inner) == 3 && inner[2] == "umask 022 && cat > .zshenv" {
			data, _ := io.ReadAll(c.Stdin)
			got, dir = string(data), d
			return nil, nil, true
		}
		return nil, nil, false
	})
	env.create(t, "sbx_1")

	if dir != filepath.Join(homesDir, "rail700") || !strings.Contains(got, "export PATH='") ||
		strings.Contains(got, "export HOME=") ||
		!strings.HasSuffix(got, "[ -r \"$HOME/.rail-env\" ] && . \"$HOME/.rail-env\"\n") {
		t.Fatalf("%s in %s", got, dir)
	}
	if shellQuote("it's") != `'it'\''s'` {
		t.Fatal(shellQuote("it's"))
	}
}

func TestCreateShellEnvFails(t *testing.T) {
	env := newTestHost(t, nil)
	env.sys.fail("cat > .zshenv")
	if _, err := env.h.create(context.Background(), createParams{Sandbox: "sbx_1", Path: filepath.Join(env.srv, "a")}); err == nil ||
		!strings.Contains(err.Error(), "rail700's .zshenv") {
		t.Fatal(err)
	}

	if env.h.st.Sandboxes["sbx_1"] != nil || len(env.sys.ran("dscl . -delete /Users/rail700")) != 1 {
		t.Fatal("kept a sandbox it couldn't make")
	}
}

func TestWriteRootFileFails(t *testing.T) {
	newTestHost(t, nil)

	dir := filepath.Join(principalsDir, "x")
	os.MkdirAll(filepath.Join(dir, "y"), 0o755)
	if err := writeRootFile(dir, []byte("x")); err == nil {
		t.Fatal("renamed onto a folder")
	}
	if _, err := os.Stat(dir + ".new"); !os.IsNotExist(err) {
		t.Fatal("left its temporary file", err)
	}
}

func TestCreateRefuses(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	for _, p := range []createParams{
		{Sandbox: "../x", Path: filepath.Join(env.srv, "x")},
		{Sandbox: "sbx_1", Path: "/etc/x"},
		{Sandbox: "sbx_1", Path: filepath.Join(env.srv, "x"), Scratch: env.srv + "/../etc"},
		{Sandbox: "sbx_1"},
	} {
		if _, err := env.h.create(ctx, p); err == nil {
			t.Fatalf("created %+v", p)
		}
	}
	env.h.isolated = false
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_1", Path: filepath.Join(env.srv, "x")}); err == nil ||
		!strings.Contains(err.Error(), "pf anchor") {
		t.Fatal(err)
	}
	env.h.isolated = true
	env.sys.fail("dscl . -list")
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_1", Path: filepath.Join(env.srv, "x")}); err == nil {
		t.Fatal("created without a user")
	}
}

func TestCreateFolders(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()

	stale := filepath.Join(env.srv, "x", "repo")
	os.MkdirAll(filepath.Join(stale, "old"), 0o755)
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_1", Path: stale}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(stale, "old")); !os.IsNotExist(err) {
		t.Fatal("stale checkout kept")
	}

	os.WriteFile(filepath.Join(env.srv, "file"), nil, 0o644)
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_2", Path: filepath.Join(env.srv, "file", "repo")}); err == nil {
		t.Fatal("made a folder under a file")
	}
	if env.h.st.Sandboxes["sbx_2"] != nil {
		t.Fatal("kept a sandbox it couldn't make")
	}

	locked := filepath.Join(env.srv, "locked")
	os.MkdirAll(filepath.Join(locked, "repo", "x"), 0o755)
	os.Chmod(locked, 0o500)
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_3", Path: filepath.Join(locked, "repo")}); err == nil {
		t.Fatal("removed what it couldn't")
	}
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_4", Path: filepath.Join(locked, "new")}); err == nil {
		t.Fatal("made what it couldn't")
	}
}

func TestDeleteFails(t *testing.T) {
	env := newTestHost(t, nil)
	env.create(t, "sbx_1")
	env.sys.setOutput("dscl . -delete", "")
	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err == nil {
		t.Fatal("deleted a user that stayed")
	}
	env.sys.mu.Lock()
	env.sys.outputs = map[string]string{}
	env.sys.mu.Unlock()
	s := env.h.st.Sandboxes["sbx_1"]
	os.Chmod(filepath.Dir(s.Path), 0o500)
	os.WriteFile(filepath.Join(s.Path, "x"), nil, 0o644)
	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err == nil {
		t.Fatal("removed a checkout it couldn't")
	}
}

func TestRecover(t *testing.T) {
	env := newTestHost(t, nil)
	st := state{
		Sandboxes: map[string]*Sandbox{
			"sbx_on":   {ID: "sbx_on", User: User{Name: "rail700", UID: 700, Home: homesDir + "/rail700"}, Active: true},
			"sbx_off":  {ID: "sbx_off", User: User{Name: "rail701", UID: 701, Home: homesDir + "/rail701"}},
			"sbx_gone": {ID: "sbx_gone", User: User{Name: "rail702", UID: 702}},
		},
		Ready: &User{Name: "rail703", UID: 703},
	}
	data, _ := json.Marshal(st)
	os.WriteFile(env.h.dir("state.json"), data, 0o600)
	for uid, name := range map[int]string{700: "rail700", 701: "rail701", 703: "rail703", 705: "rail705", 706: "other"} {
		env.sys.users[uid] = name
	}
	os.WriteFile(filepath.Join(principalsDir, "rail705"), []byte("rail705\n"), 0o644)
	if err := env.h.load(); err != nil {
		t.Fatal(err)
	}
	env.h.recover(context.Background())

	if env.h.st.Sandboxes["sbx_gone"] != nil || !slices.Equal(env.h.gone, []string{"sbx_gone"}) {
		t.Fatal(env.h.gone)
	}
	if !env.h.st.Sandboxes["sbx_on"].Active || env.h.st.Sandboxes["sbx_off"].Active || !env.h.reserved[700] {
		t.Fatal("sandboxes not taken back")
	}
	if env.h.st.Ready.UID != 703 {
		t.Fatal(env.h.st.Ready)
	}

	if len(env.sys.ran("dscl . -delete /Users/rail705")) != 1 || len(env.sys.ran("-delete /Users/other")) != 0 ||
		principals(t, "rail705") != "" {
		t.Fatal(env.sys.calls)
	}

	env.h.st.Ready = &User{Name: "rail710", UID: 710}
	env.h.recover(context.Background())
	if env.h.st.Ready != nil {
		t.Fatal(env.h.st.Ready)
	}

	env.sys.users[720] = "rail720"
	env.sys.setOutput("dscl . -delete", "")
	env.h.recover(context.Background())
	if !strings.Contains(env.log.String(), "rail720 is still there") {
		t.Fatal(env.log.String())
	}
	env.sys.fail("dscl . -list")
	env.h.recover(context.Background())
	if !strings.Contains(env.log.String(), "listing users") {
		t.Fatal(env.log.String())
	}
}

func TestRecoverRemovesHomesLeftWithoutAUser(t *testing.T) {
	env := newTestHost(t, nil)
	for _, name := range []string{"rail704", "rail900", "other"} {
		os.MkdirAll(filepath.Join(homesDir, name, "Library"), 0o755)
	}
	env.sys.users[705] = "someone"
	os.MkdirAll(filepath.Join(homesDir, "rail705"), 0o755)

	env.h.recover(context.Background())

	if _, err := os.Stat(filepath.Join(homesDir, "rail704")); !os.IsNotExist(err) {
		t.Fatal("rail704's home is still there")
	}
	for _, name := range []string{"rail900", "other", "rail705"} {
		if _, err := os.Stat(filepath.Join(homesDir, name)); err != nil {
			t.Fatal(name, err)
		}
	}
	if len(env.sys.ran("-user 704 -prune")) != 1 || len(env.sys.ran("-user 705")) != 0 {
		t.Fatal(env.sys.calls)
	}
}

func TestLoadAndSave(t *testing.T) {
	env := newTestHost(t, nil)
	if err := env.h.load(); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(env.h.dir("state.json"), []byte("{}"), 0o600)
	if err := env.h.load(); err != nil || env.h.st.Sandboxes == nil {
		t.Fatal(err)
	}
	os.WriteFile(env.h.dir("state.json"), []byte("nope"), 0o600)
	if err := env.h.load(); err == nil {
		t.Fatal("loaded junk")
	}
	os.Remove(env.h.dir("state.json"))
	os.Mkdir(env.h.dir("state.json"), 0o755)
	if err := env.h.load(); err == nil {
		t.Fatal("read a folder")
	}

	env.h.mu.Lock()
	env.h.save()
	env.h.mu.Unlock()
	os.WriteFile(filepath.Join(env.h.dir("state.json"), "x"), nil, 0o644)
	env.h.mu.Lock()
	env.h.save()
	env.h.mu.Unlock()

	os.Remove(env.h.dir("state.json.new"))
	os.Chmod(env.h.dir(), 0o500)
	env.h.mu.Lock()
	env.h.save()
	env.h.mu.Unlock()
	os.Chmod(env.h.dir(), 0o755)
	if strings.Count(env.log.String(), "saving state") != 3 {
		t.Fatal(env.log.String())
	}
}

func TestSetupFails(t *testing.T) {
	env := newTestHost(t, nil)
	env.h.cfg.StateDir = filepath.Join(env.dir, "config.json", "state")
	if err := env.h.setup(); err == nil {
		t.Fatal("made a folder under a file")
	}
	if err := env.h.Run(context.Background()); err == nil {
		t.Fatal("ran without its folders")
	}
	env = newTestHost(t, nil)
	os.Mkdir(env.h.dir("state.json"), 0o755)
	if err := env.h.Run(context.Background()); err == nil {
		t.Fatal("ran without its state")
	}
}

func TestPool(t *testing.T) {
	env := newTestHost(t, nil)
	env.h.isolated = false
	env.h.fillPool(context.Background())
	if env.h.st.Ready != nil {
		t.Fatal("made a user before pf")
	}
	env.h.isolated = true
	env.sys.fail("dscl . -create /Users/rail700 UniqueID")
	env.h.fillPool(context.Background())
	if env.h.st.Ready != nil || !strings.Contains(env.log.String(), "making the ready user") {
		t.Fatal(env.log.String())
	}
	env.sys.fails = map[string]error{}
	env.h.fillPool(context.Background())
	u, err := env.h.takeUser(context.Background())
	if err != nil || u.UID != 700 {
		t.Fatal(u, err)
	}
	env.h.bg.Wait()
	if env.h.st.Ready == nil || env.h.st.Ready.UID != 701 {
		t.Fatal(env.h.st.Ready)
	}
}

func TestReload(t *testing.T) {
	env := newTestHost(t, nil)
	writeConfig(t, env.cfg, "junk")
	if cfg := env.h.reload(); cfg != env.h.cfg || !strings.Contains(env.log.String(), "keeping the config") {
		t.Fatal(env.log.String())
	}
	c := *env.h.cfg
	c.DeveloperDir = "/Applications/Xcode-beta.app/Contents/Developer"
	writeConfig(t, env.cfg, c)
	if env.h.reload().DeveloperDir != c.DeveloperDir {
		t.Fatal("not reloaded")
	}
	c.Slots = 2
	writeConfig(t, env.cfg, c)
	env.h.reload()
	if env.h.hello(context.Background()).Slots != 2 {
		t.Fatal("slots")
	}
}

func TestUnder(t *testing.T) {
	roots := []string{"/srv/rail"}
	for path, want := range map[string]bool{
		"/srv/rail/a/repo": true, "/srv/rail": false, "/srv/railx/a": false, "srv/rail/a": false,
		"/srv/rail/a/../../etc": false, "/srv/rail/a/": false,
	} {
		if under(path, roots) != want {
			t.Errorf("under(%q) = %v", path, !want)
		}
	}
}
