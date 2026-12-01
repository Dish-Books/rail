package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
)

type Config struct {
	URL string `json:"url"`

	HostToken string `json:"host_token"`

	AccessClientID     string `json:"access_client_id"`
	AccessClientSecret string `json:"access_client_secret"`

	StateDir string `json:"state_dir"`

	PathRoots []string `json:"path_roots"`

	UIDMin int `json:"uid_min"`
	UIDMax int `json:"uid_max"`

	Slots int `json:"slots"`

	CPUs     int `json:"cpus"`
	MemoryGB int `json:"memory_gb"`

	DeveloperDir string `json:"developer_dir"`

	Env map[string]string `json:"env"`

	CacheTimeoutMinutes int `json:"cache_timeout_minutes"`

	CacheHome     []string `json:"cache_home"`
	CacheCheckout []string `json:"cache_checkout"`
}

var defaultCacheHome = []string{
	"Library/Developer/Xcode/DerivedData",
	"Library/Caches/CocoaPods",
	"Library/Caches/org.swift.swiftpm",
	".gradle/caches",
	".gradle/wrapper",
	".hex",
	".mix",
	".npm",
}

var defaultCacheCheckout = []string{"deps", "_build"}

func loadConfig(path string, euid int) (*Config, error) {
	st, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("config: %w", err)
	}
	if euid == 0 {
		if err := rootOnly(path, st); err != nil {
			return nil, err
		}
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("config: %w", err)
	}
	var c Config
	if err := json.Unmarshal(data, &c); err != nil {

		return nil, fmt.Errorf("config %s is not valid JSON", path)
	}
	if err := c.fill(); err != nil {
		return nil, fmt.Errorf("config %s: %w", path, err)
	}
	return &c, nil
}

func rootOnly(path string, st os.FileInfo) error {
	if st.Mode().Perm()&0o077 != 0 {
		return fmt.Errorf("config %s must be readable by root alone (chmod 600), not %v", path, st.Mode().Perm())
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok && sys.Uid != 0 {
		return fmt.Errorf("config %s must belong to root (chown root:wheel)", path)
	}
	return nil
}

func (c *Config) fill() error {
	u, err := url.Parse(c.URL)
	if err != nil || (u.Scheme != "wss" && u.Scheme != "ws") || u.Host == "" {
		return errors.New(`"url" must be Rail's sandbox socket, as wss://rail.dishbooks.com/sandbox/socket`)
	}
	c.URL = strings.TrimRight(c.URL, "/")
	if c.HostToken == "" {
		return errors.New(`"host_token" is missing: an admin makes one on Settings › Hosts`)
	}
	if (c.AccessClientID == "") != (c.AccessClientSecret == "") {
		return errors.New(`"access_client_id" and "access_client_secret" go together`)
	}
	if c.StateDir == "" {
		c.StateDir = "/var/rail-host"
	}
	if len(c.PathRoots) == 0 {
		c.PathRoots = []string{"/srv/rail"}
	}
	for _, r := range c.PathRoots {
		if !filepath.IsAbs(r) || filepath.Clean(r) != r || r == "/" {
			return fmt.Errorf(`"path_roots" entry %q must be a clean absolute folder other than /`, r)
		}
	}
	if c.UIDMin == 0 && c.UIDMax == 0 {
		c.UIDMin, c.UIDMax = 700, 799
	}
	if c.UIDMin <= 500 || c.UIDMax < c.UIDMin {
		return errors.New(`"uid_min" and "uid_max" must be a range above 500, where macOS's own users end`)
	}
	if c.Slots == 0 {
		c.Slots = 1
	}
	if c.CacheTimeoutMinutes == 0 {
		c.CacheTimeoutMinutes = 60
	}
	if c.CacheHome == nil {
		c.CacheHome = defaultCacheHome
	}
	if c.CacheCheckout == nil {
		c.CacheCheckout = defaultCacheCheckout
	}
	for _, p := range append(append([]string{}, c.CacheHome...), c.CacheCheckout...) {
		if !local(p) {
			return fmt.Errorf("cache path %q must be relative and stay inside its folder", p)
		}
	}
	return nil
}

func local(p string) bool {
	return p != "" && filepath.IsLocal(p)
}

func (c *Config) controlURL() string { return c.URL + "/host" }

func (c *Config) httpURL(path string) string {
	return "http" + strings.TrimPrefix(c.URL, "ws") + path
}

func (c *Config) summary() string {
	access := "none"
	if c.AccessClientID != "" {
		access = "client " + c.AccessClientID
	}
	keys := make([]string, 0, len(c.Env))
	for k := range c.Env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return fmt.Sprintf("url %s\naccess %s\nstate %s\npaths %s\nuids %d-%d\nslots %d\ndeveloper_dir %q\nenv %s",
		c.URL, access, c.StateDir, strings.Join(c.PathRoots, " "), c.UIDMin, c.UIDMax, c.Slots,
		c.DeveloperDir, strings.Join(keys, " "))
}
