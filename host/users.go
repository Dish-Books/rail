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

// User is a sandbox's macOS user: standard, never an admin, hidden from the
// login window, with a home of its own that only it can read, and in
// sandboxGroup, which sshd lets in only from loopback and only with a
// certificate Rail signed.
type User struct {
	Name string `json:"name"`
	UID  int    `json:"uid"`
	Home string `json:"home"`
}

// The folder sandbox users' homes go in; a variable so tests can use their own.
var homesDir = "/Users"

// How often a stop looks again for the user's processes.
var killPoll = 100 * time.Millisecond

// sandboxGroup is every sandbox user's group, which mac/install.sh makes and
// mac/sshd-rail-host.conf matches.
const sandboxGroup = "rail-sandbox"

func userName(uid int) string { return "rail" + strconv.Itoa(uid) }

// listUsers returns every local user's name by UID.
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

// addUser makes a new sandbox user, on the lowest UID in the range that is
// free and that nothing of rail-host's holds.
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
		// A user of the same name on another UID is left alone, too.
		if _, ok := taken[id]; !ok && !names[userName(id)] && !h.reserved[id] {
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
		// Whatever got made goes again.
		_ = h.removeUser(context.WithoutCancel(ctx), *u)
		return nil, fmt.Errorf("making sandbox user %s: %w", u.Name, err)
	}
	h.logf("made sandbox user %s", u.Name)
	return u, nil
}

func (h *Host) makeUser(ctx context.Context, u *User) error {
	// dscl, not sysadminctl: macOS 27's sysadminctl ignores -UID, and the pf
	// rule knows sandbox users only by their UIDs.
	// Nobody ever logs in as it: its password is thrown away.
	secret := make([]byte, 24)
	_, _ = rand.Read(secret)
	record := "/Users/" + u.Name
	steps := [][]string{
		{"dscl", ".", "-create", record},
		{"dscl", ".", "-create", record, "UniqueID", strconv.Itoa(u.UID)},
		// staff, as every standard user's.
		{"dscl", ".", "-create", record, "PrimaryGroupID", "20"},
		{"dscl", ".", "-create", record, "UserShell", "/bin/zsh"},
		{"dscl", ".", "-create", record, "RealName", "Rail sandbox"},
		{"dscl", ".", "-create", record, "NFSHomeDirectory", u.Home},
		{"dscl", ".", "-create", record, "IsHidden", "1"},
		{"dscl", ".", "-passwd", record, hex.EncodeToString(secret)},
		{"createhomedir", "-c", "-u", u.Name},
		// A home is group-readable by staff by default, and every sandbox user
		// is in staff.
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

// userUID reads name's UID from the local directory itself, not through the
// cache id reads, which can lag behind a change.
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

// removeUser takes away the user's principals file, stops its processes,
// deletes it and its home, and clears what it left in the shared temporary
// folders, so a user that gets its UID later finds nothing of it.
func (h *Host) removeUser(ctx context.Context, u User) error {
	// First, so no certificate lets anyone in as it meanwhile; the user goes
	// even if it can't.
	perr := os.Remove(filepath.Join(principalsDir, u.Name))
	if errors.Is(perr, fs.ErrNotExist) {
		perr = nil
	}
	h.killUser(ctx, u.UID, 2*time.Second)
	uid := strconv.Itoa(u.UID)
	// Its launchd domain, where the simulator's services run; there may be none.
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"launchctl", "bootout", "user/" + uid}})
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"dseditgroup", "-o", "edit", "-d", u.Name, "-t", "user", sandboxGroup}})
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"dscl", ".", "-delete", "/Users/" + u.Name}})
	if _, ok := h.userUID(ctx, u.Name); ok {
		return fmt.Errorf("sandbox user %s is still there after dscl -delete", u.Name)
	}
	if err := os.RemoveAll(u.Home); err != nil {
		return err
	}
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"find", "/private/tmp", "/private/var/folders", "-xdev", "-user", uid,
		"-prune", "-exec", "rm", "-rf", "{}", "+"}})
	h.mu.Lock()
	delete(h.reserved, u.UID)
	h.mu.Unlock()
	h.logf("deleted sandbox user %s", u.Name)
	return perr
}

// killUser sends TERM to every process of uid's, and KILL to what is left
// after grace.
func (h *Host) killUser(ctx context.Context, uid int, grace time.Duration) {
	id := strconv.Itoa(uid)
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"pkill", "-TERM", "-u", id}})
	if h.waitGone(ctx, id, grace) {
		return
	}
	_, _ = h.sys.Run(ctx, Cmd{Argv: []string{"pkill", "-KILL", "-u", id}})
	h.waitGone(ctx, id, 5*time.Second)
}

// waitGone waits up to d for uid to have no processes, and reports whether it
// has none.
func (h *Host) waitGone(ctx context.Context, uid string, d time.Duration) bool {
	deadline := time.Now().Add(d)
	for {
		// pgrep exits 1 when nothing matches.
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

// asUser is argv run as u in u's own launchd domain, as a user that logged in
// would run it, from dir, with only env set.
func asUser(u User, dir string, env []string, argv ...string) []string {
	a := []string{"launchctl", "asuser", strconv.Itoa(u.UID), "sudo", "-u", u.Name, "-H", "/usr/bin/env", "-i"}
	a = append(a, env...)
	a = append(a, "/bin/sh", "-c", `cd "$0" && exec "$@"`, dir)
	return append(a, argv...)
}

const defaultPath = "/opt/rail/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

// userEnv is the environment for u's commands: the basics a login would set,
// the config's, then extra's.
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
