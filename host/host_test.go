package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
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

func (e *testEnv) start(t *testing.T, id string) int {
	t.Helper()
	res, err := e.h.start(context.Background(), startParams{Sandbox: id, Token: "sandbox-token",
		Env: map[string]string{"FROM_RAIL": "1", "RAIL_SANDBOX_TOKEN": "spoofed"}, Containers: []containerSpec{postgres()}})
	if err != nil {
		t.Fatal(err)
	}
	return res.(startResult).PID
}

func withRunner(c *Config) {
	c.Runner = "/opt/rail/bin/rail-runner"
	withDocker(c)
	c.DeveloperDir = "/Applications/Xcode.app/Contents/Developer"
}

func withDocker(c *Config) {
	c.Docker = "/opt/homebrew/bin/docker"
	c.DockerHost = "unix:///Users/dishbooks/.colima/default/docker.sock"
}

// postgres is the Postgres Rail's own .rail/sandbox.yml asks for.
func postgres() containerSpec {
	return containerSpec{Name: "postgres", Image: "pgvector/pgvector:pg17-trixie",
		Args: []string{"postgres", "-c", "listen_addresses=localhost"}, Env: map[string]string{"POSTGRES_PASSWORD": "postgres"},
		Volumes: []string{"/var/lib/postgresql/data"}, Ports: []int{5432},
		Ready: []string{"pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"}}
}

func TestCreateStartStopDelete(t *testing.T) {
	env := newTestHost(t, withRunner)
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
	// Again: the same user.
	if again := env.create(t, "sbx_1"); again != res {
		t.Fatal(again)
	}
	env.h.bg.Wait()
	if env.h.st.Ready == nil || env.h.st.Ready.UID != 701 {
		t.Fatalf("no ready user: %+v", env.h.st.Ready)
	}

	pid := env.start(t, "sbx_1")
	started := env.sys.lastStarted()
	joined := strings.Join(started.Argv, " ")
	for _, want := range []string{"launchctl asuser 700 sudo -u rail700", "RAIL_SANDBOX_TOKEN=sandbox-token",
		"RAIL_SANDBOX_URL=ws://127.0.0.1:1/sandbox/socket", "RAIL_SANDBOX_UNIX_SOCKET=" + env.h.dir("relay", "sbx_1.sock"),
		"FROM_RAIL=1", "DEVELOPER_DIR=", "/opt/rail/bin/rail-runner"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("no %q in %s", want, joined)
		}
	}
	if strings.Contains(joined, "spoofed") || len(env.sys.ran("run -d --name rail-sbx_1-postgres")) != 1 {
		t.Fatal(joined)
	}
	var saved state
	data, _ := os.ReadFile(env.h.dir("state.json"))
	json.Unmarshal(data, &saved)
	if saved.Sandboxes["sbx_1"].PID != pid {
		t.Fatalf("state: %s", data)
	}
	if h := env.h.hello(context.Background()); len(h.Sandboxes) != 1 || h.Sandboxes[0].State != "running" {
		t.Fatalf("%+v", h)
	}

	// Starting again stops the runner that runs first.
	first := env.sys.proc(0)
	go func() {
		// The first start sent one too, finding nothing to stop.
		eventually(t, "TERM", func() bool { return len(env.sys.ran("pkill -TERM -u 700")) > 1 })
		first.exit(errors.New("signal: terminated"))
	}()
	env.start(t, "sbx_1")
	if strings.Contains(env.log.String(), "the runner exited") {
		t.Fatal("a runner Rail stopped was reported", env.log.String())
	}

	second := env.sys.proc(1)
	go func() {
		eventually(t, "TERM", func() bool { return len(env.sys.ran("pkill -TERM -u 700")) > 2 })
		second.exit(nil)
	}()
	if _, err := env.h.stop(context.Background(), stopParams{Sandbox: "sbx_1", GraceMs: 100}); err != nil {
		t.Fatal(err)
	}
	if env.h.anyRunning() || env.h.relays["sbx_1"] != nil {
		t.Fatal("still running")
	}
	if h := env.h.hello(context.Background()); h.Sandboxes[0].State != "stopped" {
		t.Fatalf("%+v", h)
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
	// Unknown sandboxes are done already.
	if _, err := env.h.stop(context.Background(), stopParams{Sandbox: "sbx_1"}); err != nil {
		t.Fatal(err)
	}
	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err != nil {
		t.Fatal(err)
	}
}

func TestRunnerExitsOnItsOwn(t *testing.T) {
	env := newTestHost(t, withRunner)
	env.create(t, "sbx_1")
	env.start(t, "sbx_1")
	env.sys.proc(0).exit(errors.New("exit status 1"))
	eventually(t, "the exit", func() bool { return strings.Contains(env.log.String(), "sbx_1: the runner exited: exit status 1") })
	if env.h.anyRunning() {
		t.Fatal("still running")
	}
	if env.h.st.Sandboxes["sbx_1"].PID != 0 {
		t.Fatal("pid kept")
	}
}

func TestStopRunnerThatWontGo(t *testing.T) {
	env := newTestHost(t, withRunner)
	env.create(t, "sbx_1")
	env.start(t, "sbx_1")
	env.h.stopRunner(context.Background(), env.h.st.Sandboxes["sbx_1"], time.Millisecond)
	if env.h.anyRunning() || env.h.st.Sandboxes["sbx_1"].PID != 0 {
		t.Fatal("still counted as running")
	}
	// Its exit, when it comes, is no news.
	env.sys.proc(0).exit(nil)
	env.h.bg.Wait()
	if strings.Contains(env.log.String(), "runner exited") {
		t.Fatal(env.log.String())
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
	// One left from before goes first.
	stale := filepath.Join(env.srv, "x", "repo")
	os.MkdirAll(filepath.Join(stale, "old"), 0o755)
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_1", Path: stale}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(stale, "old")); !os.IsNotExist(err) {
		t.Fatal("stale checkout kept")
	}

	// Its parent is a file.
	os.WriteFile(filepath.Join(env.srv, "file"), nil, 0o644)
	if _, err := env.h.create(ctx, createParams{Sandbox: "sbx_2", Path: filepath.Join(env.srv, "file", "repo")}); err == nil {
		t.Fatal("made a folder under a file")
	}
	if env.h.st.Sandboxes["sbx_2"] != nil {
		t.Fatal("kept a sandbox it couldn't make")
	}
	// One it can't remove, and one it can't make.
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

func TestStartFails(t *testing.T) {
	ctx := context.Background()
	env := newTestHost(t, withRunner)
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1", Token: "t"}); err == nil {
		t.Fatal("started a sandbox it doesn't have")
	}
	env.create(t, "sbx_1")
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1"}); err == nil {
		t.Fatal("started without a token")
	}

	env.sys.fail("run -d")
	pg := []containerSpec{postgres()}
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1", Token: "t", Containers: pg}); err == nil ||
		!strings.Contains(err.Error(), "starting the sandbox's postgres") || len(env.sys.started) != 0 {
		t.Fatal(err)
	}
	env.sys.fails = map[string]error{}
	env.sys.fail("rail-runner")
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1", Token: "t"}); err == nil || !strings.Contains(err.Error(), "starting the runner") {
		t.Fatal(err)
	}
	env.sys.fails = map[string]error{}

	// Its log can't be opened.
	os.Remove(env.h.dir("logs", "sbx_1.log"))
	os.Mkdir(env.h.dir("logs", "sbx_1.log"), 0o755)
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1", Token: "t"}); err == nil {
		t.Fatal("started without a log")
	}
	os.Remove(env.h.dir("logs", "sbx_1.log"))

	// The relay socket can't be made.
	os.Chmod(env.h.dir("relay"), 0o500)
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1", Token: "t"}); err == nil {
		t.Fatal("started without a relay")
	}
	os.Chmod(env.h.dir("relay"), 0o755)

	// No runner: the config names none and Rail isn't there.
	cfg := *env.h.cfg
	cfg.Runner = ""
	writeConfig(t, env.cfg, cfg)
	if _, err := env.h.start(ctx, startParams{Sandbox: "sbx_1", Token: "t"}); err == nil || !strings.Contains(err.Error(), "fetching the runner") {
		t.Fatal(err)
	}
}

func TestDeleteFails(t *testing.T) {
	env := newTestHost(t, nil)
	env.create(t, "sbx_1")
	env.sys.setOutput("dscl . -delete", "")
	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err == nil {
		t.Fatal("deleted a user that stayed")
	}
	env.sys.outputs = map[string]string{}
	s := env.h.st.Sandboxes["sbx_1"]
	os.Chmod(filepath.Dir(s.Path), 0o500)
	os.WriteFile(filepath.Join(s.Path, "x"), nil, 0o644)
	if _, err := env.h.delete(context.Background(), deleteParams{Sandbox: "sbx_1"}); err == nil {
		t.Fatal("removed a checkout it couldn't")
	}
}

func TestRecover(t *testing.T) {
	env := newTestHost(t, withRunner)
	relayDir := env.h.dir("relay")
	st := state{
		Sandboxes: map[string]*Sandbox{
			"sbx_run":     {ID: "sbx_run", User: User{Name: "rail700", UID: 700, Home: homesDir + "/rail700"}, PID: 4242},
			"sbx_stop":    {ID: "sbx_stop", User: User{Name: "rail701", UID: 701, Home: homesDir + "/rail701"}, PID: 4343},
			"sbx_gone":    {ID: "sbx_gone", User: User{Name: "rail702", UID: 702}},
			"sbx_norelay": {ID: "sbx_norelay", User: User{Name: "rail704", UID: 704, Home: homesDir + "/rail704"}, PID: 4444},
		},
		Ready: &User{Name: "rail703", UID: 703},
	}
	data, _ := json.Marshal(st)
	os.WriteFile(env.h.dir("state.json"), data, 0o600)
	for uid, name := range map[int]string{700: "rail700", 701: "rail701", 703: "rail703", 704: "rail704", 705: "rail705", 706: "other"} {
		env.sys.users[uid] = name
	}
	env.sys.alive[4242] = true
	env.sys.alive[4444] = true
	// sbx_norelay's socket path is a folder.
	os.Mkdir(filepath.Join(relayDir, "sbx_norelay.sock"), 0o755)
	os.WriteFile(filepath.Join(relayDir, "sbx_norelay.sock", "x"), nil, 0o644)
	if err := env.h.load(); err != nil {
		t.Fatal(err)
	}
	env.h.recover(context.Background())

	if env.h.st.Sandboxes["sbx_gone"] != nil || !slices.Equal(env.h.gone, []string{"sbx_gone"}) {
		t.Fatal(env.h.gone)
	}
	if env.h.runners["sbx_run"] == nil || env.h.relays["sbx_run"] == nil || env.h.st.Sandboxes["sbx_stop"].PID != 0 {
		t.Fatal("runners not taken back")
	}
	if env.h.relays["sbx_norelay"] != nil || !strings.Contains(env.log.String(), "relay for sandbox sbx_norelay") {
		t.Fatal(env.log.String())
	}
	if env.h.st.Ready.UID != 703 {
		t.Fatal(env.h.st.Ready)
	}
	// rail705 is in the range and held by nothing; "other" isn't ours.
	if len(env.sys.ran("dscl . -delete /Users/rail705")) != 1 || len(env.sys.ran("-delete /Users/other")) != 0 {
		t.Fatal(env.sys.calls)
	}

	// The adopted runner exits.
	env.sys.setAlive(4242, false)
	eventually(t, "adopted exit", func() bool {
		env.h.mu.Lock()
		defer env.h.mu.Unlock()
		return env.h.runners["sbx_run"] == nil
	})
	env.sys.setAlive(4444, false)
	env.h.bg.Wait()
	if (&adopted{pid: 4242}).Pid() != 4242 {
		t.Fatal("pid")
	}

	// A ready user that went.
	env.h.st.Ready = &User{Name: "rail710", UID: 710}
	env.h.recover(context.Background())
	if env.h.st.Ready != nil {
		t.Fatal(env.h.st.Ready)
	}
	// A user it can't delete is logged.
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

	// state.json is a folder: the rename fails.
	env.h.mu.Lock()
	env.h.save()
	env.h.mu.Unlock()
	os.WriteFile(filepath.Join(env.h.dir("state.json"), "x"), nil, 0o644)
	env.h.mu.Lock()
	env.h.save()
	env.h.mu.Unlock()
	// The state folder can't be written.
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

func TestRunTakesBackAndClosesRelays(t *testing.T) {
	env := newTestHost(t, nil)
	st := state{Sandboxes: map[string]*Sandbox{
		"sbx_run": {ID: "sbx_run", User: User{Name: "rail700", UID: 700, Home: homesDir + "/rail700"}, PID: 4242},
	}}
	data, _ := json.Marshal(st)
	os.WriteFile(env.h.dir("state.json"), data, 0o600)
	env.sys.users[700] = "rail700"
	env.sys.alive[4242] = true
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if err := env.h.Run(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(env.h.dir("relay", "sbx_run.sock")); !os.IsNotExist(err) {
		t.Fatal("relay socket left", err)
	}
}
