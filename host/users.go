package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

type User struct {
	Name string `json:"name"`
	UID  int    `json:"uid"`
	Home string `json:"home"`
}

var homesDir = "/Users"

var killPoll = 100 * time.Millisecond

const sandboxGroup = "rail-sandbox"

func userName(uid int) string { return "rail" + strconv.Itoa(uid) }

func (h *Host) listUsers(ctx context.Context) (map[int]string, error) {
	out, err := h.sys.Run(ctx, Cmd{Argv: []string{"dscl", ".", "-list", "/Users", "UniqueID"}})
	if err != nil {
		return nil, err
	}
	users := map[int]string{}
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		if len(f) != 2 {
			continue
		}
		if uid, err := strconv.Atoi(f[1]); err == nil {
			users[uid] = f[0]
		}
	}
	return users, nil
}

func (h *Host) addUser(ctx context.Context) (*User, error) {
	cfg := h.config()
	taken, err := h.listUsers(ctx)
	if err != nil {
		return nil, err
	}
	names := map[string]bool{}
	for _, name := range taken {
		names[name] = true
	}
	h.mu.Lock()
	uid := 0
	for id := cfg.UIDMin; id <= cfg.UIDMax; id++ {

		if _, ok := taken[id]; !ok && !names[userName(id)] && !h.reserved[id] && !exists(homesDir+"/"+userName(id)) {
			uid = id
			break
		}
	}
	if uid == 0 {
		h.mu.Unlock()
		return nil, fmt.Errorf("no free UID between %d and %d for a sandbox user", cfg.UIDMin, cfg.UIDMax)
	}
	h.reserved[uid] = true
	h.mu.Unlock()

	u := &User{Name: userName(uid), UID: uid, Home: homesDir + "/" + userName(uid)}
	if err := h.makeUser(ctx, u); err != nil {

		_ = h.removeUser(context.WithoutCancel(ctx), *u)
		return nil, fmt.Errorf("making sandbox user %s: %w", u.Name, err)
	}
	h.logf("made sandbox user %s", u.Name)
	return u, nil
}

func (h *Host) makeUser(ctx context.Context, u *User) error {

	secret := make([]byte, 24)
	_, _ = rand.Read(secret)
	record := "/Users/" + u.Name
	steps := [][]string{
		{"dscl", ".", "-create", record},
		{"dscl", ".", "-create", record, "UniqueID", strconv.Itoa(u.UID)},

		{"dscl", ".", "-create", record, "PrimaryGroupID", "20"},
		{"dscl", ".", "-create", record, "UserShell", "/bin/zsh"},
		{"dscl", ".", "-create", record, "RealName", "Rail sandbox"},
		{"dscl", ".", "-create", record, "NFSHomeDirectory", u.Home},
		{"dscl", ".", "-create", record, "IsHidden", "1"},
		{"dscl", ".", "-passwd", record, hex.EncodeToString(secret)},
		{"createhomedir", "-c", "-u", u.Name},

		{"chmod", "700", u.Home},
		{"dseditgroup", "-o", "edit", "-a", u.Name, "-t", "user", sandboxGroup},
	}
	for _, argv := range steps {
		if _, err := h.sys.Run(ctx, Cmd{Argv: argv}); err != nil {
			return err
		}
	}
	if uid, ok := h.userUID(ctx, u.Name); !ok || uid != u.UID {
		return fmt.Errorf("%s did not get UID %d", u.Name, u.UID)
	}
	if _, err := h.sys.Run(ctx, Cmd{Argv: []string{"dseditgroup", "-o", "checkmember", "-m", u.Name, "admin"}}); err == nil {
		return fmt.Errorf("%s is an admin", u.Name)
	}
	return nil
}

func (h *Host) userUID(ctx context.Context, name string) (int, bool) {
	out, err := h.sys.Run(ctx, Cmd{Argv: []string{"dscl", ".", "-read", "/Users/" + name, "UniqueID"}})
	if err != nil {
		return 0, false
	}
	f := strings.Fields(string(out))
	if len(f) != 2 || f[0] != "UniqueID:" {
		return 0, true
	}
	uid, err := strconv.Atoi(f[1])
	return uid, err == nil
}

func (h *Host) removeUser(ctx context.Context, u User) error {

	perr := os.Remove(filepath.Join(principalsDir, u.Name))
	if errors.Is(perr, fs.ErrNotExist) {
		perr = nil
	}
	h.killUser(ctx, u.UID, 2*time.Second)
	uid := strconv.Itoa(u.UID)

	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"launchctl", "bootout", "user/" + uid}})
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"dseditgroup", "-o", "edit", "-d", u.Name, "-t", "user", sandboxGroup}})
	out, derr := h.sys.Run(ctx, Cmd{Argv: []string{"dscl", ".", "-delete", "/Users/" + u.Name}})
	if _, ok := h.userUID(ctx, u.Name); ok {
		if derr == nil {
			derr = errors.New(tail(out))
		}
		return fmt.Errorf("sandbox user %s is still there after dscl -delete: %w", u.Name, derr)
	}
	herr := os.RemoveAll(u.Home)
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"find", "/private/tmp", "/private/var/folders", "-xdev", "-user", uid,
		"-prune", "-exec", "rm", "-rf", "{}", "+"}})
	h.mu.Lock()
	delete(h.reserved, u.UID)
	h.mu.Unlock()
	if herr != nil {
		h.logf("deleted sandbox user %s, but not its home: %v", u.Name, herr)
		return errors.Join(perr, fmt.Errorf("removing %s's home: %w", u.Name, herr))
	}
	h.logf("deleted sandbox user %s", u.Name)
	return perr
}

func exists(path string) bool {
	_, err := os.Lstat(path)
	return !errors.Is(err, fs.ErrNotExist)
}

func (h *Host) killUser(ctx context.Context, uid int, grace time.Duration) {
	id := strconv.Itoa(uid)
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"pkill", "-TERM", "-u", id}})
	if h.waitGone(ctx, id, grace) {
		return
	}
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"pkill", "-KILL", "-u", id}})
	h.waitGone(ctx, id, 5*time.Second)
}

func (h *Host) waitGone(ctx context.Context, uid string, d time.Duration) bool {
	deadline := time.Now().Add(d)
	for {

		if _, err := h.sys.Run(ctx, Cmd{Argv: []string{"pgrep", "-u", uid}}); err != nil {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(killPoll):
		}
	}
}

func asUser(u User, dir string, env []string, argv ...string) []string {
	a := []string{"launchctl", "asuser", strconv.Itoa(u.UID), "sudo", "-u", u.Name, "-H", "/usr/bin/env", "-i"}
	a = append(a, env...)
	a = append(a, "/bin/sh", "-c", `cd "$0" && exec "$@"`, dir)
	return append(a, argv...)
}

const defaultPath = "/opt/rail/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

func userEnv(cfg *Config, u User, extra map[string]string) []string {
	m := map[string]string{
		"HOME":    u.Home,
		"USER":    u.Name,
		"LOGNAME": u.Name,
		"SHELL":   "/bin/zsh",
		"LANG":    "en_US.UTF-8",
		"PATH":    defaultPath,
	}
	if cfg.DeveloperDir != "" {
		m["DEVELOPER_DIR"] = cfg.DeveloperDir
	}
	for k, v := range cfg.Env {
		m[k] = v
	}
	for k, v := range extra {
		m[k] = v
	}
	env := make([]string, 0, len(m))
	for k, v := range m {
		env = append(env, k+"="+v)
	}
	sort.Strings(env)
	return env
}
