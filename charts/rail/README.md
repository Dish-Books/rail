# Rail Helm chart

Runs Rail in a Kubernetes cluster, which also runs every task's sandbox as a pod in a namespace of its own.

## What it installs

- **Rail:** a Deployment of one pod, with strategy `Recreate`.
  - An init container runs the migrations before each start.
  - Rail's disk is an `emptyDir` at `/srv/rail`. It holds only clones and task repos, which Rail rebuilds after a restart.
- **Services:**
  - `<release>-rail` on port 4000, for the web app.
  - `<release>-rail-sandbox-socket` on port 4001, which task pods dial.
  - An Ingress, optionally.
- **A ServiceAccount**, annotated for Workload Identity.
- **The sandbox namespace** (`rail-sandboxes`), created with Pod Security `restricted` and kept when the release is uninstalled, so that removing Rail never deletes a task's disk. It holds:
  - a Role and RoleBinding that let Rail's identity create, read and delete pods and create and delete disks there, and nothing else;
  - a NetworkPolicy: task pods accept no connections, and reach only DNS, Rail's socket and the internet outside private ranges.

## Before installing

Rail signs in to the cluster as its Google service account, through Workload Identity on GKE. That identity needs:

- `roles/container.clusterViewer` on the cluster's project;
- a Workload Identity binding to the chart's ServiceAccount (`<release>-rail` in the release's namespace).

The chart binds it into the sandbox namespace.

Create a Secret in the release's namespace whose keys become Rail's environment:

| Key | |
|---|---|
| `DATABASE_URL` | Rail's Postgres |
| `SECRET_KEY_BASE`, `CLOAK_KEY_V1` | Phoenix's signing key and the key for encrypted columns |
| `GITHUB_APP_ID`, `GITHUB_APP_PRIVATE_KEY`, `GITHUB_WEBHOOK_SECRET`, `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | the GitHub App and sign-in |
| `STORAGE_ENDPOINT`, `STORAGE_REGION`, `STORAGE_BUCKET`, `STORAGE_ACCESS_KEY_ID`, `STORAGE_SECRET_ACCESS_KEY` | the bucket for images, design pages and demo video |
| anything else Rail reads | Slack, Cloudflare Access, PostHog |

## Install

```bash
helm install rail charts/rail -n rail --create-namespace -f values.yaml
```

The values used for GKE are in `ci/gke-values.yaml`. Each value is described in `values.schema.json`. The required ones are:
- `host`
- `existingSecret`
- `serviceAccount.googleServiceAccount` (or `sandboxes.rbac.user`)
- `sandboxes.privateNetworks`: the cluster's pod range. Rail refuses the sandbox socket from anywhere else.

Rail needs Workload Identity to reach the cluster, so on a cluster outside GKE it starts without working sandboxes.
