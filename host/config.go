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

// Config is rail-host's config file. It holds the host's control token and
// its Cloudflare Access service token, so it must be root's and readable by
// root alone: loadConfig refuses it otherwise.
type Config struct {
	// Rail's sandbox socket, as wss://rail.dishbooks.com/sandbox/socket. The
	// control socket is <url>/host.
	URL string `json:"url"`
	// The host's control token, shown once when an admin adds the host on
	// Settings › Hosts.
	HostToken string `json:"host_token"`
	// The host's Cloudflare Access service token, from Terraform in the
	// DishBooks repo. Both or neither.
	AccessClientID     string `json:"access_client_id"`
	AccessClientSecret string `json:"access_client_secret"`

	// Where rail-host keeps its state, relay sockets, logs, caches and the
	// runner. Default /var/rail-host.
	StateDir string `json:"state_dir"`
	// The only folders a sandbox's checkout and scratch folder may be made
	// under. Default /srv/rail.
	PathRoots []string `json:"path_roots"`
	// The user IDs sandbox users get, which the pf anchor keeps off the local
	// network. Default 700 to 799.
	UIDMin int `json:"uid_min"`
	UIDMax int `json:"uid_max"`

	// How many sandboxes may run at once. Default 1.
	Slots int `json:"slots"`
	// What sandboxes may use; 0 for all the CPUs, and the memory less 3 GB.
	CPUs     int `json:"cpus"`
	MemoryGB int `json:"memory_gb"`

	// The docker CLI rail-host runs, as root, for the containers a project's
	// .rail/sandbox.yml asks for, and the daemon it talks to (colima's socket);
	// empty for none, and a project that asks for any fails to start.
	Docker     string `json:"docker"`
	DockerHost string `json:"docker_host"`
	// The Xcode every sandbox uses, as DEVELOPER_DIR; empty for xcode-select's.
	// Read again before each start, so a new Xcode takes effect at the next task.
	DeveloperDir string `json:"developer_dir"`
	// Set for every command a sandbox user runs (PATH, ANDROID_HOME, ...).
	Env map[string]string `json:"env"`

	// A runner to start instead of the one rail-host fetches from Rail.
	Runner string `json:"runner"`

	// How long a project's setup command may take building its cache.
	// Default 60.
	CacheTimeoutMinutes int `json:"cache_timeout_minutes"`
	// What a cache keeps, relative to the build user's home and to the
	// checkout.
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

// loadConfig reads path, refusing a file anyone but root could read when
// rail-host runs as root (euid 0).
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
		// Never the file's text: it holds the tokens.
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

// local reports whether p is a relative path that stays inside its folder.
func local(p string) bool {
	return p != "" && filepath.IsLocal(p)
}

// controlURL is the control socket's: <url>/host.
func (c *Config) controlURL() string { return c.URL + "/host" }

// runnerURL is what a sandbox's runner dials. It speaks plain HTTP to
// rail-host's relay socket, which makes the TLS connection to Rail, so its
// scheme is ws.
func (c *Config) runnerURL() string {
	return "ws" + strings.TrimPrefix(strings.TrimPrefix(c.URL, "wss"), "ws")
}

// httpURL is <url><path> over HTTP(S), for what rail-host fetches from Rail.
func (c *Config) httpURL(path string) string {
	return "http" + strings.TrimPrefix(c.URL, "ws") + path
}

// summary describes the config without its secrets, for -check.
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
	return fmt.Sprintf("url %s\naccess %s\nstate %s\npaths %s\nuids %d-%d\nslots %d\ndocker %q at %q\ndeveloper_dir %q\nenv %s",
		c.URL, access, c.StateDir, strings.Join(c.PathRoots, " "), c.UIDMin, c.UIDMax, c.Slots, c.Docker, c.DockerHost,
		c.DeveloperDir, strings.Join(keys, " "))
}
