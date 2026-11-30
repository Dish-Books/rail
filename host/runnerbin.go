package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
)

// runner is the rail-runner to start: the config's, or Rail's own darwin
// build, fetched again whenever Rail has a newer one, so the Mac's runner is
// always the one Rail speaks to.
func (h *Host) runner(ctx context.Context) (string, error) {
	cfg := h.config()
	if cfg.Runner != "" {
		return cfg.Runner, nil
	}
	path := filepath.Join(cfg.StateDir, "bin", "rail-runner")
	if err := h.fetchRunner(ctx, cfg, path); err != nil {
		if _, serr := os.Stat(path); serr == nil {
			h.logf("keeping the runner rail-host has: %v", err)
			return path, nil
		}
		return "", fmt.Errorf("fetching the runner from Rail: %w", err)
	}
	return path, nil
}

func (h *Host) fetchRunner(ctx context.Context, cfg *Config, path string) error {
	hdr := http.Header{}
	if sum := fileSum(path); sum != "" {
		hdr.Set("If-None-Match", `"`+sum+`"`)
	}
	resp, err := h.get(ctx, cfg, "/host/runner", hdr)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusNotModified:
		return nil
	case http.StatusOK:
	default:
		return fmt.Errorf("Rail answered %s", resp.Status)
	}
	tmp := path + ".new"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, resp.Body)
	f.Close()
	if err == nil {
		err = os.Chmod(tmp, 0o755)
	}
	if err == nil {
		err = os.Rename(tmp, path)
	}
	if err != nil {
		os.Remove(tmp)
		return err
	}
	h.logf("fetched rail-runner %s from Rail", fileSum(path))
	return nil
}

// fileSum is the hex SHA-256 of path's contents, or "" when it can't be read.
func fileSum(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	s := sha256.New()
	if _, err := io.Copy(s, f); err != nil {
		return ""
	}
	return hex.EncodeToString(s.Sum(nil))
}
