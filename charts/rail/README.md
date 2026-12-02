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
- **A ServiceAccount**, the only identity Rail has: it signs Rail in to the cluster, and to Google through Workload Identity Federation.
- **The sandbox namespace** (`rail-sandboxes`), created with Pod Security `restricted` and kept when the release is uninstalled, so that removing Rail never deletes a task's disk. It holds:
  - a Role and RoleBinding that let Rail's ServiceAccount create, read and delete pods and create and delete disks there, and nothing else;
  - a NetworkPolicy: task pods accept no connections, and reach only DNS, Rail's socket and the internet outside private ranges.

## Before installing

There is no Google service account to make. Rail signs in to the cluster with its pod's ServiceAccount token, and the chart's RBAC is all it needs there.

For Google's APIs (Vertex embeddings, speech, and the bucket when no `STORAGE_ACCESS_KEY_ID` is set), Rail uses the token GKE's metadata server issues for that same ServiceAccount through Workload Identity Federation. Grant IAM roles straight to its principal, `principal://iam.googleapis.com/projects/<number>/locations/global/workloadIdentityPools/<project>.svc.id.goog/subject/ns/<namespace>/sa/<release>-rail`:
- `roles/aiplatform.user` for embeddings and speech;
- `roles/storage.objectUser` on the bucket, if Rail reaches it without keys.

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
- `sandboxes.privateNetworks`: the cluster's pod range. Rail refuses the sandbox socket from anywhere else.

Outside GKE there is no metadata server for Google's APIs, so Rail runs only on GKE for now.
