# Org and repository setup

What a GitHub org, and each repository in it, needs before Rail can work on it. The machine itself is covered in `docs/machine-setup.md`. Like that file, every step here has a check an LLM agent can run and report on.

## 1. The GitHub App

Rail reaches repositories as a GitHub App, never as a person: it clones, fetches, pushes, opens pull requests and, for GitHub-tracked projects, reads and writes issues with a short-lived installation token.

Create it in the org: Settings > Developer settings > GitHub Apps > New GitHub App.

- Homepage URL: Rail's URL (`http://localhost:4000` on a laptop).
- Callback URL and Setup URL: leave empty.
- Webhook: Active, URL `https://<rail-host>/webhooks/github`, and a secret you generate (`openssl rand -hex 32`), which also goes in Rail's `GITHUB_WEBHOOK_SECRET`. Unset, Rail falls back to a placeholder, as it does for its other variables, so set it before turning the webhook on.
- Repository permissions:

  | Permission | Access | Why |
  |---|---|---|
  | Contents | Read and write | clone, push, compare commits |
  | Pull requests | Read and write | open, update, mark ready, read reviews |
  | Issues | Read and write | GitHub-tracked projects: issues, comments, `rail:` labels |
  | Workflows | Read and write | only if agents may edit `.github/workflows`; GitHub refuses those pushes without it |
  | Checks | Read | CodeRabbit's check run, which says when a review Rail asked for is done |
  | Metadata | Read | set by GitHub |

- Subscribe to events: **Pull request**, so a merge on GitHub finishes its ticket, and **Check run**, so Rail hears when CodeRabbit finishes a review. Rail answers every other event as ignored. The events only show once the webhook is Active.
- Where can it be installed: only this account.

Then on the App's page:

- Note the **App ID** (a number, not the client id). It goes in `GITHUB_APP_ID`.
- Generate a private key. It goes in `GITHUB_APP_PRIVATE_KEY` as a path to the `.pem`.
- Install App, on the org, for all repositories or the ones Rail should work on. The installation page's URL ends in the **installation id**: `github.com/organizations/<org>/settings/installations/<id>`.

**Changing permissions later.** A permission added to the App does not reach an installation until an org owner accepts it: the installation page shows a banner to review and accept the request. Until then the tokens lack it, and Rail says so (for issues: "The GitHub App needs Issues: read and write on this repository").

Check, with the App's id and key: mint a JWT, then `POST /app/installations/<id>/access_tokens`. The `permissions` in the response include `contents: write`, `pull_requests: write` and, for GitHub-tracked projects, `issues: write`. A token from the same response can `GET /repos/<org>/<repo>` for each repository Rail should reach.

## 2. Signing in with GitHub (optional)

Without Cloudflare Access, this is how people sign in, rather than `/dev/login`. With Access set up, people sign in through Access and a developer uses it to connect GitHub from Settings > Connected accounts, which approving, merging and commit signing need. Create an OAuth App (Settings > Developer settings > OAuth Apps) with callback `https://<rail-host>/auth/github/callback`, and put its credentials in `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET`. This is separate from the GitHub App above.

## 3. Choosing an issue tracker

Each project picks one, and keeps it once it has issues.

- **GitHub Issues.** Nothing to set up beyond the App's Issues permission and webhook. Saving the project creates nine `rail:` labels in the repository (states and priorities). The Issues page's Sync button pulls every open issue and those closed in the last 30 days; after that, the App's webhook brings each change as it happens. An open issue with no `rail:` label counts as Backlog. Issues are named `<key>#<number>`, such as `foo#267`, and a pull request Rail opens closes its issue on merge (`Closes #N`; on Linear, `Closes ENG-123` does it when the workspace has Linear's GitHub integration).
- **Linear.** Add the workspace in Settings > Linear Workspaces, then give the project its team key.
- **Rail.** Rail keeps the issues itself and names them `<key>-<number>`, such as `RAIL-12`, numbering each project from 1. There is no Sync button, since nothing lives elsewhere to pull. A pull request merged on GitHub into the default branch moves its issue to Done. Design screenshots, demo videos and files people attach go in a private bucket, served only through Rail to people who can open the project. Rail reaches it over the S3 API, so Cloudflare R2, Google Cloud Storage or Amazon S3 will do, and only Rail can reach it: no sandbox can. Create a private bucket. On GCS, give Rail's own service account Storage Object Admin on it and set only `STORAGE_ENDPOINT` and `STORAGE_BUCKET`, since Rail signs in as that account with no key. On R2 or S3, also create keys that can read and write the bucket (an R2 API token with Object Read & Write, or an IAM user's access key) and set `STORAGE_ACCESS_KEY_ID` and `STORAGE_SECRET_ACCESS_KEY`, plus `STORAGE_REGION` for S3 (`docs/machine-setup.md`, step 6). Check: approve the plan of a task with a picked design, and its screenshot shows in the design section on the issue page.

## 4. Preparing each repository

Rail runs every task in a sandbox of its own, several at once: a disk holding the task's checkout, and while the task has work a container on it ([docs/sandbox-socket.md](sandbox-socket.md)). Anything a task starts (a dev server, tests) must not collide with another task's.

**Isolate ports and databases.** Every process Rail starts in a task's checkout (the setup script, CI, the agents) gets `RAIL_WORKTREE_SLOT` and `RAIL_PORT_BASE`. Read them in the dev and test config. For a Phoenix app:

```elixir
# config/dev.exs
rail_db_suffix = if slot = System.get_env("RAIL_WORKTREE_SLOT"), do: "_rail#{slot}", else: ""
# database: "myapp_dev#{rail_db_suffix}"
port = String.to_integer(System.get_env("PORT") || System.get_env("RAIL_PORT_BASE") || "4000")

# config/test.exs: the same suffix on myapp_test, and port RAIL_PORT_BASE + 2
```

Outside Rail none of these is set, so nothing changes for people.

**Sandbox containers.** Rail starts nothing beside a sandbox that the project doesn't ask for, Postgres included. A project lists the services its sandboxes need in `.rail/sandbox.yml` on its default branch, read each time a sandbox starts:

```yaml
containers:
  - name: postgres
    image: pgvector/pgvector:pg17-trixie
    args: [postgres, -c, listen_addresses=localhost, -c, max_connections=200]
    env:
      POSTGRES_PASSWORD: postgres
    volumes: [/var/lib/postgresql/data]
    ports: [5432]
    ready: [pg_isready, -q, -h, 127.0.0.1, -U, postgres]
  - name: gotenberg
    image: gotenberg/gotenberg:8
    args: [gotenberg, --api-port=3001]
    ports: [3001]
```

Each entry is said the way a Kubernetes pod's container is, so the same file serves every engine. On Rail's Docker host each is a container of its own in the sandbox's network namespace; on a k8s host it maps one to one onto a container in the sandbox's pod; on a Mac host it runs in the Mac's Docker with its `ports` published on the Mac's loopback (docs/mac-host.md). Every way, the project's config reaches it on `localhost` at the port it listens on, and no two may listen on the same port.

| Key | |
|---|---|
| `name` | required; lowercase letters, digits and dashes. `browser` is Rail's own |
| `image` | required. Rail pulls a public image the host lacks; a private one must already be on the host |
| `command` | replaces the image's entrypoint, as in a pod. With no `args`, the image's command goes too |
| `args` | replaces the image's command |
| `env` | a map of names to values |
| `volumes` | paths in the container kept on the sandbox's disk, so they outlive the container and go when the task's checkout does |
| `ports` | the ports it listens on, as a pod's `containerPort`s. A Mac publishes them and waits for each to answer, so list every one the sandbox reaches |
| `ready` | a command run in the container, as its own user, until it exits 0. The sandbox runs nothing until every container with one has passed it, for up to a minute in all |

A file Rail can't read, or that asks for something it can't run, fails the sandbox's start with what is wrong with it. A change to the file reaches sandboxes once it is merged, at their next start. A sandbox reaches nothing else on Rail's host: a service the project needs is in this file, started in the sandbox by the setup script, or reached over the internet.

**A setup script.** It runs once in each new task's checkout, from its root, before any agent starts there, except Plan's, which starts beside it. It should leave a checkout that can compile, test and serve: fetch dependencies, install assets, create and migrate the databases. The checkout stays on the sandbox's disk between turns, so it runs once per task. There is no project clone beside it to copy a build cache from: a project that wants a fast first compile names a **sandbox image** with its toolchain and warmed `deps` and `_build`, which its own CI builds from the default branch and pushes. Never treat a checkout as the main one while `RAIL_WORKTREE_SLOT` is set. Commit it executable (`chmod +x`); Rail runs it as `./<path>`.

The script, CI and the agents run in the task's sandbox, which sees its checkout and the installed toolchain, read only, from the project's image or Rail's. Nothing in the sandbox can install a tool or write into the toolchain: a tool the branch adds fails with a read-only error until the Toolchain Command has installed it from the default branch, or the project's image has it, and so does a global install such as `npm install -g`, `gem install` or `pip install` outside a virtualenv. Install packages into the checkout instead.

The checkout is the sandbox's own, `.git` and all: Rail never runs git in it. Its `origin` is Rail, which takes pushes to the task's branch only, and fetches `origin/*` as GitHub has them. Commits are signed with the ticket owner's key, which stays with Rail: the sandbox asks Rail to sign each one. Rail pushes to GitHub itself.

**A CI command.** What Rail runs on every commit the engineer finishes, before it is pushed, for example `mix test`. Rail pushes a commit only once CI has passed on it, and the commit pushed is the one CI ran on. CI runs with no GitHub credential, since it runs the branch's own scripts: it cannot push, and needs nothing private from GitHub. It gets the ticket owner's git identity, and `RAIL_PUSHES_RECEIPT=1`.

**No hooks.** Rail runs none of a project's git hooks, `pre-push` included, in the task's checkout or the project's clone: a hook a branch installs is code an agent may have written, and Rail's git runs beside its GitHub token. Anything a hook did belongs in the CI command. A project whose pre-push hook verified a record of a CI run has CI leave that record instead: when the CI command leaves a ref named `refs/ci-receipts/<tree>` in the checkout, for the tree of the commit it ran on, Rail pushes it with the branch, in one atomic push. It pushes a receipt only for a tree it saw CI pass on, never one for another tree the checkout holds. A CI that pushes its own receipt elsewhere should leave it in the checkout when `RAIL_PUSHES_RECEIPT` is set. Rail's own `scripts/ci.sh` does, and writes one that `pr.yaml` verifies.

**CodeRabbit (optional).** Install the CodeRabbit GitHub App on the repository and commit a `.coderabbit.yaml` that turns automatic reviews off (`reviews.auto_review.enabled: false`), as Rail's own does. Rail pushes every round, and each push would otherwise spend a review from the hourly allowance. A person asks for a review from the task page instead, with a comment from their own GitHub account, so they need GitHub connected. Leave `reviews.review_progress` on: its check run is how Rail knows the review is done.

**Prompts (optional).** A stage runs `.rail/prompts/<stage>.md` from the repository's default branch when it exists, and the role's own prompt otherwise.

These have to be on the default branch: Rail starts every task from it.

Check, in a scratch clone of the project with `RAIL_WORKTREE_SLOT=999 RAIL_PORT_BASE=29900` exported: the setup script exits 0, the CI command passes, and the databases it used carry the `_rail999` suffix. Then delete the scratch clone and drop those databases.

## 5. The clone Rail works from

Give Rail a clone of its own; never point it at a checkout someone works in. Rail detaches that checkout's HEAD and force-moves its default branch to `origin`'s on every fetch. It clones each new task from it, and clones a checkout of the default branch from it for each support, triage, issue chat and curator pass and for the toolchain install.

`origin` decides how Rail authenticates:

- **HTTPS** (`https://github.com/<org>/<repo>.git`): Rail pushes with the App's token. Works anywhere, including sandboxes and servers.
- **SSH** (`git@github.com:...` or a host alias from `~/.ssh/config`): git ignores the token and pushes with the SSH key of whoever runs Rail. Works only on that machine, and a passphrase-protected key needs `ssh-agent` running, because Rail runs git with no terminal. Rail runs git with plain `ssh`, whatever `core.sshCommand` says, so a key or option goes in `~/.ssh/config` or in `GIT_SSH_COMMAND` in Rail's environment.

Rail pushes from this clone, never from a task's checkout: it fetches the commit from the checkout into the clone and pushes it from there, so only the clone's config and credentials touch `origin`.

Check: `git -C <clone> remote get-url origin` is the URL you meant, and `GIT_TERMINAL_PROMPT=0 git -C <clone> fetch origin` succeeds.

## 6. Registering the project

Settings > Projects > New Project:

| Field | Value |
|---|---|
| Project Name | anything |
| GitHub Repository | `<org>/<repo>` |
| Installation ID | from step 1 |
| Default Branch | usually `main` |
| Issue Tracker | GitHub Issues, Linear or Rail |
| Key | Linear: the team's key. GitHub Issues: names its issues (`key#123`), defaults to the repo's name. Rail: names its issues (`KEY-12`). Fixed once there are issues |
| Linear Workspace | Linear only |
| Clone Path | the clone from step 5 |
| Worktree Setup Script | the script from step 4, relative to the repo root |
| CI command | from step 4 |

Check, for a GitHub-tracked project: the repository has the nine `rail:` labels within a minute of saving, Sync on the Issues page lists the repository's open issues, and an issue edited on GitHub changes in Rail within seconds. The App's Advanced tab lists each delivery with Rail's response, which is the place to look when one does not.

**A Rail on a laptop.** GitHub cannot reach `localhost`, so deliveries go through a relay. Create a channel at https://smee.io, make its URL the App's webhook URL, and run `npx smee-client --url https://smee.io/<channel> --target http://localhost:4000/webhooks/github` (with your `PORT`) while Rail runs. Signatures pass through unchanged.

## 7. Roles

Every stage runs as a role of the project: its agent CLI, model and prompt. A project without a role for a stage cannot start that stage. In Settings > Roles, either copy the roles of a project that has them (Copy roles) or create one per stage. The model each role names must be listed on a signed-in backend (`docs/machine-setup.md`, step 9).

Check: Settings > Roles lists a role for each of plan, engineer, review, QA and demo for the project, and every model they name appears on a ready backend.

## 8. First task

Pick a small issue and start Plan. Starting makes you the issue's owner, which Rail needs before it moves a tracker's status forward. On a Linear project that takes a linked Linear account. Without one the issue stays unassigned until you link it and press Claim on the task page. A run tab appears on the task within seconds. On a GitHub-tracked project the issue's label moves to `rail:in-progress`, then `rail:in-review` once review starts. On a project Rail tracks itself, the issue moves to In Progress, In Review and Done with its task whether or not anyone owns it.

## 9. People's Claude

A person adds Rail to their own Claude Code, Claude Desktop or claude.ai at `<Rail's URL>/mcp`, and Claude signs in through Rail's consent page (Settings > Connected accounts shows the command and the address). Only testers and devs with GitHub connected can connect; Rail refuses a support person's Claude. Claude calls Rail from outside, with no Cloudflare Access cookie, so behind Access these paths need an application of their own with a Bypass policy:

| Path | Why |
|---|---|
| `/mcp` | Claude's MCP calls, each carrying the person's Rail token |
| `/.well-known/oauth-protected-resource` | where Claude finds the server that issues tokens for `/mcp` |
| `/.well-known/oauth-authorization-server` | the consent page, token and registration addresses |
| `/oauth/register` | Claude registering itself as a client |
| `/oauth/token` | Claude exchanging its code and refreshing its token |

- **`/mcp/internal`** is where Rail's own agents call, on localhost. Give it an Access application of its own that keeps the usual policy, since it is more specific than the `/mcp` bypass and would otherwise inherit it.
- **`/oauth/mcp/authorize`** stays behind Access. The person opens it in their own browser, signed in to Access already.
- **Registration is open to any client,** so add a Cloudflare rate-limiting rule on `/oauth/register`: 20 requests an hour from one IP, blocked for an hour.

Check: run `claude mcp add --transport http rail <Rail's URL>/mcp`, then `/mcp` in Claude Code and choose to authenticate. Rail's consent page opens in the browser, Allow returns to Claude, and Claude lists Rail's twelve tools: its ticket tools, from `list_projects` to `create_comment`, and its review tools, `list_tasks`, `list_findings` and `decide_finding`. The connection shows on Connected accounts.
