package main

import (
	"context"
	"fmt"
)

// postgresScript starts the user's own Postgres on its loopback, where a
// project's config looks for one, as each Docker sandbox has beside it. Its
// data is in the user's home, so it goes with the user. Loopback connections
// are trusted, which takes Docker's postgres/postgres login too.
const postgresScript = `set -e
D="$HOME/.rail/postgres"
mkdir -p "$HOME/.rail"
if [ ! -f "$D/PG_VERSION" ]; then
  "$PG/initdb" -D "$D" -U postgres --auth=trust -E UTF8 >"$HOME/.rail/initdb.log" 2>&1
fi
if ! "$PG/pg_ctl" -D "$D" status >/dev/null 2>&1; then
  "$PG/pg_ctl" -D "$D" -l "$HOME/.rail/postgres.log" -w -t 60 \
    -o "-c listen_addresses=localhost -c max_connections=200 -k $HOME/.rail" start >/dev/null
fi`

// startPostgres starts u's Postgres, when the config names one.
func (h *Host) startPostgres(ctx context.Context, cfg *Config, u User) error {
	if cfg.PostgresBin == "" {
		return nil
	}
	env := userEnv(cfg, u, map[string]string{"PG": cfg.PostgresBin})
	if _, err := h.sys.Run(ctx, Cmd{Argv: asUser(u, u.Home, env, "/bin/sh", "-c", postgresScript)}); err != nil {
		return fmt.Errorf("starting %s's Postgres: %w", u.Name, err)
	}
	return nil
}
