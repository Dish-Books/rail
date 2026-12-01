package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

const dockerHost = "/opt/homebrew/bin/docker --host unix:///Users/dishbooks/.colima/default/docker.sock"

func dockerCfg() *Config {
	c := &Config{}
	withDocker(c)
	return c
}

func TestStartContainers(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	// Left from a sandbox whose runner isn't running, from this one's last start, and from one running now.
	env.sys.setOutput("ps -a --filter label=dev.railai.sidecar --format", "c1 sbx_old\nc2 sbx_1\nc3 sbx_live\n")
	env.h.runners["sbx_live"] = &running{}

	gotenberg := containerSpec{Name: "gotenberg", Image: "gotenberg/gotenberg:8", Command: []string{"gotenberg", "--log-level=info"},
		Args: []string{"--api-port=3001"}, Env: map[string]string{"B": "2", "A": "1"}, Ports: []int{3001}}
	if err := env.h.startContainers(ctx, dockerCfg(), "sbx_1", []containerSpec{postgres(), gotenberg}, 1000); err != nil {
		t.Fatal(err)
	}

	if rm := env.sys.ran(dockerHost + " rm -f"); len(rm) != 1 || strings.Join(rm[0], " ") != dockerHost+" rm -f c1 c2" {
		t.Fatal(rm)
	}
	// Named as Rail's own Docker host names it (Sandbox.container_volume/3).
	vol := containerVolume("sbx_1", "postgres", "/var/lib/postgresql/data")
	if vol != "rail-sbx_1-postgres-dc8f97c3" {
		t.Fatal(vol)
	}
	for _, want := range []string{
		dockerHost + " volume create --label dev.railai.task-sandbox=sbx_1 " + vol,
		dockerHost + " run -d --name rail-sbx_1-postgres --label dev.railai.sidecar=sbx_1 -p 127.0.0.1:5432:5432 " +
			"--mount type=volume,source=" + vol + ",target=/var/lib/postgresql/data -e POSTGRES_PASSWORD=postgres " +
			"pgvector/pgvector:pg17-trixie postgres -c listen_addresses=localhost",
		// As in a pod: the command replaces the entrypoint, and its args follow the rest of it.
		dockerHost + " run -d --name rail-sbx_1-gotenberg --label dev.railai.sidecar=sbx_1 -p 127.0.0.1:3001:3001 " +
			"-e A=1 -e B=2 --entrypoint=gotenberg gotenberg/gotenberg:8 --log-level=info --api-port=3001",
		dockerHost + " exec rail-sbx_1-postgres pg_isready -q -h 127.0.0.1 -U postgres",
	} {
		if got := env.sys.ran(want); len(got) != 1 {
			t.Errorf("ran %q %d times", want, len(got))
		}
	}
	if len(env.sys.ran("exec rail-sbx_1-gotenberg")) != 0 {
		t.Fatal("checked a container with no ready check")
	}
}

func TestStartContainersWaits(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	checks := 0
	env.sys.setHook(func(c Cmd, _ []string, _ string) ([]byte, error, bool) {
		if strings.Contains(strings.Join(c.Argv, " "), " exec ") {
			checks++
			if checks < 3 {
				return []byte("no response"), errors.New("exit status 2"), true
			}
		}
		return nil, nil, false
	})
	dials := 0
	setVar(t, &dialPort, func(port int) error {
		dials++
		if dials < 2 {
			return errors.New("connection refused")
		}
		return nil
	})
	// No ready_ms takes the default.
	if err := env.h.startContainers(ctx, dockerCfg(), "sbx_1", []containerSpec{postgres()}, 0); err != nil || checks != 3 || dials != 2 {
		t.Fatal(err, checks, dials)
	}

	// One that never answers fails, saying which and how.
	checks = -1000
	err := env.h.startContainers(ctx, dockerCfg(), "sbx_1", []containerSpec{postgres()}, 5)
	if err == nil || !strings.Contains(err.Error(), "postgres did not pass its ready check in time: exit status 2") {
		t.Fatal(err)
	}
	checks = 1000
	setVar(t, &dialPort, func(int) error { return errors.New("connection refused") })
	err = env.h.startContainers(ctx, dockerCfg(), "sbx_1", []containerSpec{postgres()}, 5)
	if err == nil || !strings.Contains(err.Error(), "postgres did not answer on port 5432 in time") {
		t.Fatal(err)
	}

	// Nor does it outlast its call.
	setVar(t, &readyPoll, time.Hour)
	done, cancel := context.WithCancel(ctx)
	cancel()
	if err := env.h.startContainers(done, dockerCfg(), "sbx_1", []containerSpec{postgres()}, 60_000); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}

func TestStartContainersRefuses(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	if err := env.h.startContainers(ctx, &Config{}, "sbx_1", nil, 0); err != nil || len(env.sys.calls) != 0 {
		t.Fatal(err, env.sys.calls)
	}
	if err := env.h.startContainers(ctx, &Config{}, "sbx_1", []containerSpec{postgres()}, 0); !errors.Is(err, errNoDocker) {
		t.Fatal(err)
	}
	for what, edit := range map[string]func(*containerSpec){
		"lowercase":           func(c *containerSpec) { c.Name = "-rm" },
		"bad image":           func(c *containerSpec) { c.Image = "--privileged" },
		"starts with nothing": func(c *containerSpec) { c.Command = []string{""} },
		"ready check":         func(c *containerSpec) { c.Ready = []string{} },
		"clean absolute":      func(c *containerSpec) { c.Volumes = []string{"/data:/etc"} },
		"is not one":          func(c *containerSpec) { c.Ports = []int{70000} },
		"env name":            func(c *containerSpec) { c.Env = map[string]string{"A=B": "c"} },
	} {
		c := postgres()
		edit(&c)
		if err := env.h.startContainers(ctx, dockerCfg(), "sbx_1", []containerSpec{c}, 0); err == nil || !strings.Contains(err.Error(), what) {
			t.Errorf("%s: %v", what, err)
		}
	}
	if len(env.sys.calls) != 0 {
		t.Fatal("ran docker for a container it refused", env.sys.calls)
	}

	for _, step := range []string{"ps -a", "rm -f", "volume create", "run -d"} {
		env.sys.fails = map[string]error{}
		env.sys.setOutput("ps -a --filter", "c1 sbx_old\n")
		env.sys.fail(step)
		if err := env.h.startContainers(ctx, dockerCfg(), "sbx_1", []containerSpec{postgres()}, 0); err == nil {
			t.Errorf("started with %s failing", step)
		}
	}
}

func TestRemoveContainers(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	if err := env.h.removeContainers(ctx, &Config{}, "sbx_1", true); err != nil || len(env.sys.calls) != 0 {
		t.Fatal(err, env.sys.calls)
	}

	env.sys.setOutput("ps -aq", "c1\nc2\n")
	env.sys.setOutput("volume ls", "v1\n")
	if err := env.h.removeContainers(ctx, dockerCfg(), "sbx_1", false); err != nil || len(env.sys.ran("volume ls")) != 0 {
		t.Fatal(err)
	}
	if err := env.h.removeContainers(ctx, dockerCfg(), "sbx_1", true); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		dockerHost + " ps -aq --filter label=dev.railai.sidecar=sbx_1",
		dockerHost + " rm -f c1 c2",
		dockerHost + " volume ls -q --filter label=dev.railai.task-sandbox=sbx_1",
		dockerHost + " volume rm -f v1",
	} {
		if len(env.sys.ran(want)) == 0 {
			t.Errorf("never ran %q", want)
		}
	}

	env.sys.fail("ps -aq")
	if err := env.h.removeContainers(ctx, dockerCfg(), "sbx_1", true); err == nil || !strings.Contains(err.Error(), "listing sbx_1's") {
		t.Fatal(err)
	}
	env.sys.fails = map[string]error{}
	env.sys.fail("volume rm")
	if err := env.h.removeContainers(ctx, dockerCfg(), "sbx_1", true); err == nil || !strings.Contains(err.Error(), "removing sbx_1's") {
		t.Fatal(err)
	}

	// A Docker that can't be reached keeps a deleted sandbox's volumes, and the log says so; its user goes all the same.
	env.sys.fails = map[string]error{}
	cfg := *env.h.cfg
	withDocker(&cfg)
	writeConfig(t, env.cfg, cfg)
	env.h.reload()
	env.create(t, "sbx_2")
	env.sys.fail("ps -aq")
	if _, err := env.h.stop(ctx, stopParams{Sandbox: "sbx_2"}); err != nil {
		t.Fatal(err)
	}
	if _, err := env.h.delete(ctx, deleteParams{Sandbox: "sbx_2"}); err != nil || len(env.sys.ran("dscl . -delete /Users/rail700")) != 1 {
		t.Fatal(err)
	}
	if strings.Count(env.log.String(), "sandbox sbx_2: listing sbx_2's containers") != 2 {
		t.Fatal(env.log.String())
	}
}

func TestDialPort(t *testing.T) {
	// Nothing listens on port 1.
	if err := dialPort(1); err == nil {
		t.Fatal("port 1 answered")
	}
}
