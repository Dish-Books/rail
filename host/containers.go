package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

// containerSpec is one container a project's .rail/sandbox.yml asks for, as
// Rail sends it: said as a pod's container is (docs/org-setup.md).
type containerSpec struct {
	Name    string            `json:"name"`
	Image   string            `json:"image"`
	Command []string          `json:"command"`
	Args    []string          `json:"args"`
	Env     map[string]string `json:"env"`
	Volumes []string          `json:"volumes"`
	Ports   []int             `json:"ports"`
	Ready   []string          `json:"ready"`
}

// The labels Rail's own Docker host puts on a sandbox's containers and
// volumes, so both engines' are found the same way.
const (
	sidecarLabel = "dev.railai.sidecar"
	volumeLabel  = "dev.railai.task-sandbox"
)

var containerName = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$`)

// How long the containers have to answer when Rail doesn't say, and how often
// they are asked.
var (
	defaultReady = time.Minute
	readyPoll    = 250 * time.Millisecond
)

// dialPort reports whether something answers on the Mac's loopback at port,
// where Docker publishes a container's ports.
var dialPort = func(port int) error {
	c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), time.Second)
	if err == nil {
		c.Close()
	}
	return err
}

var errNoDocker = errors.New(`the project asks for containers, and this host has no "docker" in its config`)

// check refuses what Rail validated already: rail-host runs it as root, so it
// takes nothing on trust that could read as a flag of docker's.
func (c containerSpec) check() error {
	bad := func(what string) error { return fmt.Errorf("container %q: %s", c.Name, what) }
	switch {
	case !containerName.MatchString(c.Name):
		return bad("its name must be lowercase letters, digits and dashes")
	case c.Image == "" || strings.HasPrefix(c.Image, "-"):
		return bad("bad image")
	case len(c.Command) > 0 && c.Command[0] == "":
		return bad("its command starts with nothing")
	case c.Ready != nil && len(c.Ready) == 0:
		return bad("its ready check is empty")
	}
	for _, v := range c.Volumes {
		if !filepath.IsAbs(v) || filepath.Clean(v) != v || strings.Contains(v, ":") {
			return bad(fmt.Sprintf("volume %q must be a clean absolute path", v))
		}
	}
	for _, p := range c.Ports {
		if p < 1 || p > 65535 {
			return bad(fmt.Sprintf("port %d is not one", p))
		}
	}
	for k := range c.Env {
		if k == "" || strings.Contains(k, "=") {
			return bad(fmt.Sprintf("env name %q", k))
		}
	}
	return nil
}

// docker runs the docker CLI against the config's daemon, as root: sandbox
// users can't reach it.
func (h *Host) docker(ctx context.Context, cfg *Config, args ...string) ([]byte, error) {
	argv := []string{cfg.Docker}
	if cfg.DockerHost != "" {
		argv = append(argv, "--host", cfg.DockerHost)
	}
	return h.sys.Run(ctx, Cmd{Argv: append(argv, args...)})
}

// containerVolume is where owner's container name keeps path, named as Rail's
// own Docker host names it.
func containerVolume(owner, name, path string) string {
	sum := sha256.Sum256([]byte(path))
	return fmt.Sprintf("rail-%s-%s-%s", owner, name, hex.EncodeToString(sum[:])[:8])
}

// startContainers runs owner's containers in the Mac's Docker, each port
// published on the Mac's loopback, and waits until each passes its ready
// check and answers on its ports. A container left from owner's last start
// goes first, as does any of an owner whose runner isn't running, which would
// hold the ports: the Mac runs one sandbox at a time.
func (h *Host) startContainers(ctx context.Context, cfg *Config, owner string, specs []containerSpec, readyMs int) error {
	if len(specs) == 0 {
		return nil
	}
	if cfg.Docker == "" {
		return errNoDocker
	}
	for _, c := range specs {
		if err := c.check(); err != nil {
			return err
		}
	}
	if err := h.sweepContainers(ctx, cfg, owner); err != nil {
		return err
	}
	for _, c := range specs {
		if err := h.runContainer(ctx, cfg, owner, c); err != nil {
			return err
		}
	}
	wait := time.Duration(readyMs) * time.Millisecond
	if wait <= 0 {
		wait = defaultReady
	}
	deadline := time.Now().Add(wait)
	for _, c := range specs {
		if err := h.awaitContainer(ctx, cfg, owner, c, deadline); err != nil {
			return err
		}
	}
	return nil
}

// sweepContainers removes owner's containers and those of every owner whose
// runner isn't running.
func (h *Host) sweepContainers(ctx context.Context, cfg *Config, owner string) error {
	out, err := h.docker(ctx, cfg, "ps", "-a", "--filter", "label="+sidecarLabel,
		"--format", `{{.ID}} {{.Label "`+sidecarLabel+`"}}`)
	if err != nil {
		return err
	}
	var ids []string
	h.mu.Lock()
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		id, of, _ := strings.Cut(line, " ")
		if id != "" && (of == owner || h.runners[of] == nil) {
			ids = append(ids, id)
		}
	}
	h.mu.Unlock()
	if len(ids) == 0 {
		return nil
	}
	_, err = h.docker(ctx, cfg, append([]string{"rm", "-f"}, ids...)...)
	return err
}

func (h *Host) runContainer(ctx context.Context, cfg *Config, owner string, c containerSpec) error {
	args := []string{"run", "-d", "--name", "rail-" + owner + "-" + c.Name, "--label", sidecarLabel + "=" + owner}
	for _, p := range c.Ports {
		args = append(args, "-p", fmt.Sprintf("127.0.0.1:%d:%d", p, p))
	}
	for _, path := range c.Volumes {
		vol := containerVolume(owner, c.Name, path)
		if _, err := h.docker(ctx, cfg, "volume", "create", "--label", volumeLabel+"="+owner, vol); err != nil {
			return err
		}
		args = append(args, "--mount", "type=volume,source="+vol+",target="+path)
	}
	keys := make([]string, 0, len(c.Env))
	for k := range c.Env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		args = append(args, "-e", k+"="+c.Env[k])
	}
	// As in a pod: command replaces the entrypoint, and the image's command
	// goes with it.
	var rest []string
	if len(c.Command) > 0 {
		args = append(args, "--entrypoint="+c.Command[0])
		rest = c.Command[1:]
	}
	args = append(append(append(args, c.Image), rest...), c.Args...)
	if _, err := h.docker(ctx, cfg, args...); err != nil {
		return fmt.Errorf("starting the sandbox's %s: %w", c.Name, err)
	}
	return nil
}

// awaitContainer waits for c's ready check, as the container's own user, then
// for each of its ports on the Mac's loopback.
func (h *Host) awaitContainer(ctx context.Context, cfg *Config, owner string, c containerSpec, deadline time.Time) error {
	if c.Ready != nil {
		check := append([]string{"exec", "rail-" + owner + "-" + c.Name}, c.Ready...)
		if err := until(ctx, deadline, func() error { _, err := h.docker(ctx, cfg, check...); return err }); err != nil {
			return fmt.Errorf("the sandbox's %s did not pass its ready check in time: %w", c.Name, err)
		}
	}
	for _, p := range c.Ports {
		if err := until(ctx, deadline, func() error { return dialPort(p) }); err != nil {
			return fmt.Errorf("the sandbox's %s did not answer on port %d in time: %w", c.Name, p, err)
		}
	}
	return nil
}

// until tries f until it succeeds, the deadline passes or ctx ends, and
// returns its last error.
func until(ctx context.Context, deadline time.Time, f func() error) error {
	for {
		err := f()
		if err == nil || !time.Now().Before(deadline) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(readyPoll):
		}
	}
}

// removeContainers removes owner's containers, and with volumes its volumes
// too. A host with no Docker has none.
func (h *Host) removeContainers(ctx context.Context, cfg *Config, owner string, volumes bool) error {
	if cfg.Docker == "" {
		return nil
	}
	if err := h.removeLabelled(ctx, cfg, owner, []string{"ps", "-aq", "--filter", "label=" + sidecarLabel + "=" + owner},
		[]string{"rm", "-f"}); err != nil || !volumes {
		return err
	}
	return h.removeLabelled(ctx, cfg, owner, []string{"volume", "ls", "-q", "--filter", "label=" + volumeLabel + "=" + owner},
		[]string{"volume", "rm", "-f"})
}

func (h *Host) removeLabelled(ctx context.Context, cfg *Config, owner string, list, remove []string) error {
	out, err := h.docker(ctx, cfg, list...)
	if err != nil {
		return fmt.Errorf("listing %s's containers: %w", owner, err)
	}
	ids := strings.Fields(string(out))
	if len(ids) == 0 {
		return nil
	}
	if _, err := h.docker(ctx, cfg, append(remove, ids...)...); err != nil {
		return fmt.Errorf("removing %s's containers: %w", owner, err)
	}
	return nil
}
