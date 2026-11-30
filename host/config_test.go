package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestLoadConfigDefaults(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.json")
	writeConfig(t, path, map[string]any{"url": "wss://rail.test/sandbox/socket/", "host_token": "t"})
	c, err := loadConfig(path, 1000)
	if err != nil {
		t.Fatal(err)
	}
	if c.URL != "wss://rail.test/sandbox/socket" || c.StateDir != "/var/rail-host" || c.PathRoots[0] != "/srv/rail" ||
		c.UIDMin != 700 || c.UIDMax != 799 || c.Slots != 1 || c.CacheTimeoutMinutes != 60 ||
		len(c.CacheHome) != len(defaultCacheHome) || len(c.CacheCheckout) != 2 {
		t.Fatalf("defaults: %+v", c)
	}
	if c.controlURL() != "wss://rail.test/sandbox/socket/host" {
		t.Fatal(c.controlURL())
	}
	if c.runnerURL() != "ws://rail.test/sandbox/socket" {
		t.Fatal(c.runnerURL())
	}
	if c.httpURL("/host/runner") != "https://rail.test/sandbox/socket/host/runner" {
		t.Fatal(c.httpURL("/host/runner"))
	}
	plain := Config{URL: "ws://127.0.0.1:4000/sandbox/socket"}
	if plain.runnerURL() != plain.URL || plain.httpURL("") != "http://127.0.0.1:4000/sandbox/socket" {
		t.Fatal(plain.runnerURL(), plain.httpURL(""))
	}
}

func TestLoadConfigRefuses(t *testing.T) {
	ok := map[string]any{"url": "wss://rail.test/sandbox/socket", "host_token": "t"}
	with := func(k string, v any) map[string]any {
		m := map[string]any{}
		for key, val := range ok {
			m[key] = val
		}
		m[k] = v
		return m
	}
	cases := map[string]struct {
		config any
		want   string
	}{
		"url":           {with("url", "https://rail.test"), `"url" must be`},
		"bad url":       {with("url", "wss://%zz"), `"url" must be`},
		"no host":       {with("url", "wss:///sandbox/socket"), `"url" must be`},
		"token":         {with("host_token", ""), `"host_token" is missing`},
		"access":        {with("access_client_id", "id"), "go together"},
		"root":          {with("path_roots", []string{"/"}), "clean absolute"},
		"relative root": {with("path_roots", []string{"srv"}), "clean absolute"},
		"uids":          {with("uid_min", 400), "above 500"},
		"uid order":     {with("uid_max", 1), "above 500"},
		"cache path":    {with("cache_home", []string{"../x"}), "must be relative"},
		"empty path":    {with("cache_checkout", []string{""}), "must be relative"},
		"json":          {"not an object", "not valid JSON"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "config.json")
			writeConfig(t, path, tc.config)
			_, err := loadConfig(path, 1000)
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want %q", err, tc.want)
			}
		})
	}
}

func TestLoadConfigRootOnly(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "config.json")
	writeConfig(t, path, map[string]any{"url": "wss://rail.test/sandbox/socket", "host_token": "secret-token"})

	// As root, a file the test owns is someone else's.
	if _, err := loadConfig(path, 0); err == nil || !strings.Contains(err.Error(), "must belong to root") {
		t.Fatal(err)
	}
	os.Chmod(path, 0o644)
	if _, err := loadConfig(path, 0); err == nil || !strings.Contains(err.Error(), "chmod 600") {
		t.Fatal(err)
	}
	if _, err := loadConfig(filepath.Join(dir, "missing.json"), 0); err == nil {
		t.Fatal("a missing file loaded")
	}
	// A file that can be stat'ed but not read.
	os.Chmod(path, 0o000)
	defer os.Chmod(path, 0o600)
	if os.Getuid() != 0 {
		if _, err := loadConfig(path, 1000); err == nil || strings.Contains(err.Error(), "secret-token") {
			t.Fatal(err)
		}
	}
}

func TestConfigSummaryHasNoSecrets(t *testing.T) {
	c := Config{URL: "wss://rail.test/sandbox/socket", HostToken: "host-secret", AccessClientID: "client.access",
		AccessClientSecret: "access-secret", Env: map[string]string{"B": "x", "A": "y"}}
	if err := c.fill(); err != nil {
		t.Fatal(err)
	}
	s := c.summary()
	if strings.Contains(s, "secret") || !strings.Contains(s, "client client.access") || !strings.Contains(s, "env A B") {
		t.Fatal(s)
	}
	c.AccessClientID = ""
	if !strings.Contains(c.summary(), "access none") {
		t.Fatal(c.summary())
	}
}

type rootFile struct{}

func (rootFile) Name() string       { return "config.json" }
func (rootFile) Size() int64        { return 0 }
func (rootFile) Mode() fs.FileMode  { return 0o600 }
func (rootFile) ModTime() time.Time { return time.Time{} }
func (rootFile) IsDir() bool        { return false }
func (rootFile) Sys() any           { return &syscall.Stat_t{Uid: 0} }

func TestRootOnlyAcceptsRoots(t *testing.T) {
	if err := rootOnly("config.json", rootFile{}); err != nil {
		t.Fatal(err)
	}
}
