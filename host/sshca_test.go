package main

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
)

// pubKey is an OpenSSH public key line of type typ, its blob saying blobType.
func pubKey(typ, blobType string) string {
	blob := binary.BigEndian.AppendUint32(nil, uint32(len(blobType)))
	blob = append(blob, blobType...)
	blob = append(blob, make([]byte, 32)...)
	return typ + " " + base64.StdEncoding.EncodeToString(blob) + " rail-ca"
}

func caHost(t *testing.T, serve func(http.ResponseWriter, *http.Request)) (*testEnv, *fakeRail) {
	rail := newFakeRail(t, false)
	rail.sshCA = serve
	env := newTestHost(t, func(c *Config) {
		c.URL = rail.url()
		c.AccessClientID = "client.access"
		c.AccessClientSecret = "access-secret"
	})
	return env, rail
}

func TestSyncCA(t *testing.T) {
	key := pubKey("ssh-ed25519", "ssh-ed25519")
	var mu sync.Mutex
	body := "\n" + key + "\r\n\n"
	env, rail := caHost(t, func(w http.ResponseWriter, _ *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		io.WriteString(w, body)
	})

	// It fetches on connecting to Rail, as the host.
	serve(t, env)
	rail.accept(t)
	eventually(t, "the CA", func() bool {
		data, _ := os.ReadFile(caPath)
		return string(data) == key+"\n"
	})
	env.h.bg.Wait()
	if h := rail.lastHeader(); h.Get("X-Rail-Host-Token") != "host-token" || h.Get("Cf-Access-Client-Secret") != "access-secret" {
		t.Fatal(h)
	}
	if st, _ := os.Stat(caPath); st.Mode().Perm() != 0o644 || !slices.Contains(env.owns, caPath+".new 0:0") {
		t.Fatal(st.Mode(), env.owns)
	}

	// The same CA is left be; a new one replaces it.
	env.h.syncCA(context.Background())
	if strings.Count(env.log.String(), "installed Rail's SSH CA") != 1 {
		t.Fatal(env.log.String())
	}
	mu.Lock()
	body = key + "\n" + pubKey("ecdsa-sha2-nistp256", "ecdsa-sha2-nistp256") + "\n"
	want := body
	mu.Unlock()
	env.h.syncCA(context.Background())
	if data, _ := os.ReadFile(caPath); string(data) != want {
		t.Fatalf("%q", data)
	}
}

func TestSyncCAKeepsWhatItHas(t *testing.T) {
	good := pubKey("ssh-ed25519", "ssh-ed25519")
	cases := map[string]struct {
		serve func(http.ResponseWriter, *http.Request)
		want  string
	}{
		"missing":    {http.NotFound, "Rail answered 404"},
		"junk":       {text("<html>Access denied</html>"), "something other than an SSH public key"},
		"empty":      {text("\n\n"), "no key"},
		"one field":  {text("ssh-ed25519"), "something other"},
		"bad base64": {text("ssh-ed25519 !!!!"), "something other"},
		"short blob": {text("ssh-ed25519 AAA="), "something other"},
		"wrong type": {text(pubKey("ssh-ed25519", "ssh-rsa")), "something other"},
		"long type":  {text("ssh-ed25519 " + base64.StdEncoding.EncodeToString([]byte{0, 0, 0, 9, 'x'})), "something other"},
		"too big":    {text(good + "\n" + strings.Repeat(" ", maxCA)), "over 65536 bytes"},
		"cut short": {func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Length", "100")
			io.WriteString(w, "ssh-")
		}, "unexpected EOF"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			env, _ := caHost(t, tc.serve)
			os.WriteFile(caPath, []byte("kept\n"), 0o644)
			env.h.syncCA(context.Background())
			if !strings.Contains(env.log.String(), "Rail's SSH CA: ") || !strings.Contains(env.log.String(), tc.want) {
				t.Fatal(env.log.String())
			}
			if data, _ := os.ReadFile(caPath); string(data) != "kept\n" {
				t.Fatalf("%q", data)
			}
		})
	}

	t.Run("rail down", func(t *testing.T) {
		env, rail := caHost(t, text(good))
		rail.srv.Close()
		env.h.syncCA(context.Background())
		if !strings.Contains(env.log.String(), "Rail's SSH CA: ") {
			t.Fatal(env.log.String())
		}
	})
	t.Run("can't write", func(t *testing.T) {
		env, _ := caHost(t, text(good))
		setVar(t, &caPath, filepath.Join(env.dir, "missing", "ssh_ca.pub"))
		env.h.syncCA(context.Background())
		if !strings.Contains(env.log.String(), "no such file") {
			t.Fatal(env.log.String())
		}
	})
}

func text(body string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, body) }
}
