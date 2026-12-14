# Local CI

`mise run ci` runs every gate, then pushes a receipt. On a PR, GitHub verifies the receipt instead of repeating the work; the suite itself runs on GitHub only on merge to `main`. This is the dishbooks setup ([its docs/local-ci.md](https://github.com/Dish-Books/dishbooks/blob/main/docs/local-ci.md)) with Rail's gates.

```bash
mise run ci
```

| Lane | Gates |
|---|---|
| dev (`_build/dev`) | compile (clean, no warnings) → format, credo, deps.audit, sobelow, assets (the app bundle, the design overlay and the design kit) |
| test (`_build/test`) | ecto.create/migrate, tests with coverage held at 100% |
| tooling (no mix) | biome: the assets' tests (`pnpm test`), then `biome ci` |
| `credo/` | the subproject's own gates, coverage held at 100% |
| runner (no mix) | `rail-runner`'s Go module: `gofmt`, `go vet`, `go test -race` |
| host (no mix) | `rail-host`'s Go module: `gofmt`, `go vet`, `go test -race` with coverage held at 100% (all but `main`) |
| chart (no mix) | the Helm chart in `charts/rail`: `helm lint --strict`, then its helm-unittest suites in `charts/rail/tests` |

The lanes run in parallel after a serial prelude that installs any tool in `mise.toml` the machine lacks, waits for Postgres at `DB_HOST`/`DB_PORT`, runs `deps.get` and installs the assets' packages. A failing gate doesn't stop the others, so one pass shows everything that is broken.

`--fast` skips the clean rebuild and writes no receipt. `--no-push` keeps the receipt local. `--serial` runs the lanes one at a time.

## The receipt

Keyed on `HEAD^{tree}`, so amend, rebase or reword of an unchanged tree keeps it. `ci.sh` refuses to write one from a dirty working tree. The payload (tree, gates, toolchain versions) is pushed as a commit to `refs/ci-receipts/<tree>` alongside `sig`, its sha256 digest.

The digest catches a corrupt or hand-edited payload, not a forged one: there is no key. Trust rests on push access to origin, since only writers can create `refs/ci-receipts/*` and they can push code anyway. This matches devhub's setup.

`scripts/ci-verify-receipt.sh` rejects a receipt whose digest, tree, gate set or toolchain versions don't match, or whose unchanged lanes did change (see the pre-push hook below). It cannot tell whether the gates passed, only that someone with push access says they did — a speed optimization on a trusted team, not a security boundary.

| Event | Workflow | What runs |
|---|---|---|
| Pull request | `pr.yaml` | `Verify Local CI` only |
| Push to `main` | `tests.yaml` | `scripts/ci.sh --fast` against a Postgres service; Slack on failure |

A PR with no valid receipt fails, with no fallback, so fork and Dependabot PRs need someone to push the branch from this repo and run `mise run ci`.

## The pre-push hook

`prek` installs a `pre-push` shim (`.pre-commit-config.yaml`) that runs the same lanes through `scripts/ci-lanes.sh`, one hook per lane. The prelude checks for a receipt first: when one covers the tree, every later hook no-ops, so `mise run ci` then `git push` doesn't pay twice. Otherwise the lanes run, a failing gate blocks the push, and the receipt hook writes and pushes the receipt. A receipt that exists only in this clone gets published.

The hook runs only the lanes whose files the branch changed since it left `origin/main` (the merge-base). The rest stand on main's own run of the full suite (`tests.yaml`):

| Lane | Runs when the branch changes |
|---|---|
| dev, test | anything but `runner/`, `host/`, `charts/`, `docs/`, `.github/` and top-level `*.md` |
| tooling | `assets/` |
| `credo/` | `credo/` |
| runner | `runner/` |
| host | `host/` |
| chart | `charts/` |

A change to `scripts/`, `mise.toml` or `.pre-commit-config.yaml` runs every lane, and so does a branch with no merge-base with `origin/main`. The prelude skips Postgres and `deps.get` when neither app lane runs, and `pnpm install` when neither dev nor tooling does. The receipt lists the lanes it ran under `gates`, the rest under `unchanged`, with the merge-base as `base`; the verifier accepts that only when `base` is on `origin/main` and none of the unchanged lanes' files differ between it and the tree. The paths live in `lane_paths` in `scripts/ci-receipt.sh`, which both read. `mise run ci` still runs every lane.

Staged or untracked changes block the hook, since the gates would test a tree other than the one being pushed. `git push --no-verify` skips it. It is HEAD-based, so push from the branch you tested.

Rail runs no hooks, so its pushes never reach this one. Rail's CI runs `mise run ci` with no credential and `RAIL_PUSHES_RECEIPT=1`, which keeps the receipt local; when the run passes, Rail pushes that receipt along with the branch (`docs/org-setup.md`, step 4).

By hand, with no receipt pushed:

```bash
mise exec -- env CI_NO_PUSH=1 prek run --hook-stage pre-push --all-files
```

## A task's checkout

Rail runs each task in a pod of its own, from the `rail-sandbox` image (`images/rail-sandbox/Dockerfile`), with its own Postgres from `.rail/sandbox.yml`. `scripts/setup.sh` runs once in each new checkout: it fetches what the branch changed and creates and migrates `rail_dev` and `rail_test`.

## Setup

`mise install` pins `prek` and installs the pre-push shim, once per clone. No key is needed.

In GitHub, add the repo secret `SLACK_WEBHOOK_URL` and make `Verify Local CI` a required check.
