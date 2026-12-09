package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestAddUser(t *testing.T) {
	env := newTestHost(t, nil)
	env.sys.users[700] = "someone"
	env.h.reserved[701] = true
	u, err := env.h.addUser(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if u.Name != "rail702" || u.UID != 702 || u.Home != filepath.Join(homesDir, "rail702") {
		t.Fatalf("%+v", u)
	}
	if len(env.sys.ran("dscl . -create /Users/rail702 UniqueID 702")) != 1 || len(env.sys.ran("dscl . -passwd /Users/rail702")) != 1 {
		t.Fatal(env.sys.calls)
	}
	if len(env.sys.ran("IsHidden 1")) != 1 || len(env.sys.ran("dseditgroup -o checkmember -m rail702 admin")) != 1 ||
		!env.sys.inGroup("rail702") {
		t.Fatal(env.sys.calls)
	}
	if st, _ := os.Stat(u.Home); st.Mode().Perm() != 0o700 {
		t.Fatal(st.Mode())
	}
	if !env.h.reserved[702] {
		t.Fatal("UID not reserved")
	}
}

func TestAddUserFails(t *testing.T) {
	t.Run("no free UID", func(t *testing.T) {
		env := newTestHost(t, func(c *Config) { c.UIDMin, c.UIDMax = 700, 700 })
		env.sys.users[700] = "taken"
		if _, err := env.h.addUser(context.Background()); err == nil || !strings.Contains(err.Error(), "no free UID") {
			t.Fatal(err)
		}
	})
	t.Run("dscl", func(t *testing.T) {
		env := newTestHost(t, nil)
		env.sys.fail("dscl . -list")
		if _, err := env.h.addUser(context.Background()); err == nil {
			t.Fatal("made a user without listing users")
		}
	})
	for name, setup := range map[string]func(*fakeSys){
		"dscl create": func(f *fakeSys) { f.fail("dscl . -create /Users/rail700 UniqueID") },
		"not made":    func(f *fakeSys) { f.setOutput("-read /Users/rail700 UniqueID", "UniqueID: 12\n") },
		"admin":       func(f *fakeSys) { f.admins["rail700"] = true },
	} {
		t.Run(name, func(t *testing.T) {
			env := newTestHost(t, nil)
			setup(env.sys)
			if _, err := env.h.addUser(context.Background()); err == nil || !strings.Contains(err.Error(), "making sandbox user rail700") {
				t.Fatal(err)
			}

			if env.h.reserved[700] != (name == "not made") {
				t.Fatal("reserved:", env.h.reserved[700])
			}
			if len(env.sys.ran("dscl . -delete /Users/rail700")) != 1 {
				t.Fatal("the half-made user wasn't deleted")
			}
		})
	}
}

func TestAddUserSkipsTakenNames(t *testing.T) {
	env := newTestHost(t, nil)

	env.sys.users[502] = "rail700"
	u, err := env.h.addUser(context.Background())
	if err != nil || u.UID != 701 {
		t.Fatal(u, err)
	}
}

func TestUserUID(t *testing.T) {
	env := newTestHost(t, nil)
	env.sys.setOutput("-read /Users/odd UniqueID", "UniqueID:\n 700 701\n")
	if uid, ok := env.h.userUID(context.Background(), "odd"); !ok || uid != 0 {
		t.Fatal(uid, ok)
	}
	env.sys.setOutput("-read /Users/nan UniqueID", "UniqueID: x\n")
	if _, ok := env.h.userUID(context.Background(), "nan"); ok {
		t.Fatal("read a UID that isn't a number")
	}
}

func TestRemoveUser(t *testing.T) {
	env := newTestHost(t, nil)
	u, _ := env.h.addUser(context.Background())
	env.sys.linger = 2
	if err := env.h.removeUser(context.Background(), *u); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"pkill -TERM -u 700", "launchctl bootout user/700", "-user 700 -prune"} {
		if len(env.sys.ran(want)) == 0 {
			t.Fatalf("no %q in %v", want, env.sys.calls)
		}
	}
	if _, err := os.Stat(u.Home); !os.IsNotExist(err) {
		t.Fatal("home still there")
	}

	u, _ = env.h.addUser(context.Background())
	env.sys.setOutput("dscl . -delete", "")
	if err := env.h.removeUser(context.Background(), *u); err == nil || !strings.Contains(err.Error(), "still there") {
		t.Fatal(err)
	}
	env.sys.setFail("dscl . -delete", errors.New("eDSPermissionError"))
	if err := env.h.removeUser(context.Background(), *u); err == nil || !strings.Contains(err.Error(), "still there after dscl -delete: eDSPermissionError") {
		t.Fatal(err)
	}

	env.sys.outputs = map[string]string{}
	locked := filepath.Join(env.dir, "locked")
	os.MkdirAll(filepath.Join(locked, "home", "x"), 0o755)
	os.Chmod(locked, 0o500)
	if err := env.h.removeUser(context.Background(), User{Name: "rail799", UID: 799, Home: filepath.Join(locked, "home")}); err == nil {
		t.Fatal("removed a home it couldn't")
	}
}

func TestRemoveUserKeepsNoUIDForAHomeItCannotRemove(t *testing.T) {
	env := newTestHost(t, func(c *Config) { c.UIDMin, c.UIDMax = 700, 701 })
	u, _ := env.h.addUser(context.Background())
	os.MkdirAll(filepath.Join(u.Home, "Library", "x"), 0o755)
	os.Chmod(filepath.Join(u.Home, "Library"), 0o500)
	t.Cleanup(func() { os.Chmod(filepath.Join(u.Home, "Library"), 0o755) })

	if err := env.h.removeUser(context.Background(), *u); err == nil || !strings.Contains(err.Error(), "removing rail700's home") {
		t.Fatal(err)
	}
	if env.h.reserved[700] || !strings.Contains(env.log.String(), "deleted sandbox user rail700, but not its home") {
		t.Fatal(env.h.reserved, env.log.String())
	}
	next, err := env.h.addUser(context.Background())
	if err != nil || next.UID != 701 {
		t.Fatal(next, err)
	}
	if _, err := env.h.addUser(context.Background()); err == nil || !strings.Contains(err.Error(), "no free UID") {
		t.Fatal(err)
	}
}

func TestKillUser(t *testing.T) {
	env := newTestHost(t, nil)

	env.sys.linger = 1000
	go func() {
		eventually(t, "KILL", func() bool { return len(env.sys.ran("pkill -KILL")) > 0 })
		env.sys.mu.Lock()
		env.sys.linger = 0
		env.sys.mu.Unlock()
	}()
	env.h.killUser(context.Background(), 700, 5*time.Millisecond)
	if len(env.sys.ran("pkill -KILL -u 700")) != 1 {
		t.Fatal(env.sys.calls)
	}

	env.sys.linger = 1000
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if env.h.waitGone(ctx, "700", time.Hour) {
		t.Fatal("gone while processes linger")
	}
}

func TestAsUserAndEnv(t *testing.T) {
	u := User{Name: "rail700", UID: 700, Home: "/Users/rail700"}
	argv := asUser(u, "/srv/x", []string{"A=1"}, "echo", "hi")
	want := []string{"launchctl", "asuser", "700", "sudo", "-u", "rail700", "-H", "/usr/bin/env", "-i", "A=1",
		"/bin/sh", "-c", `cd "$0" && exec "$@"`, "/srv/x", "echo", "hi"}
	if !slices.Equal(argv, want) {
		t.Fatal(argv)
	}
	env := userEnv(&Config{DeveloperDir: "/Applications/Xcode-27.app/Contents/Developer", Env: map[string]string{"PATH": "/p", "X": "1"}},
		u, map[string]string{"X": "2"})
	for _, want := range []string{"HOME=/Users/rail700", "USER=rail700", "PATH=/p", "X=2",
		"DEVELOPER_DIR=/Applications/Xcode-27.app/Contents/Developer"} {
		if !slices.Contains(env, want) {
			t.Fatalf("no %s in %v", want, env)
		}
	}
	if !slices.IsSorted(env) {
		t.Fatal(env)
	}
	if slices.ContainsFunc(userEnv(&Config{}, u, nil), func(s string) bool { return strings.HasPrefix(s, "DEVELOPER_DIR") }) {
		t.Fatal("DEVELOPER_DIR without one configured")
	}
}
