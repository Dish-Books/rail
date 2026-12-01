# A k8s sandbox host

A k8s host runs Rail's web sandboxes as pods in a Kubernetes cluster, with no shared file system and no VM of their own. Rail drives the cluster through its API (`Rail.Tools.KubeEngine`, `Rail.Tools.Clients.Kube`); each pod's `rail-runner` dials Rail's socket and reaches Rail over nothing else (docs/sandbox-socket.md). Rail itself runs in the same cluster, as its Google service account through Workload Identity; this is how to set the cluster up for its sandboxes. The cluster in mind is DishBooks' existing prod GKE Standard cluster, on a node pool of its own: `c4a-standard-16` (Axion, arm64), fixed size, no autoscaling, tainted for sandboxes.

Nothing here is applied by Rail or its CI: an admin applies the manifests in `docs/k8s/` and adds the host on Settings › Hosts.

## What a sandbox gets

| Step | What Rail does |
|---|---|
| make the disk | two PersistentVolumeClaims (ReadWriteOnce, Hyperdisk Balanced on C4A) in the host's namespace: `rail-<sandbox>` for the checkout, with its Postgres's data in a folder beside it, and `rail-<sandbox>-scratch` for the scratch folder |
| start | a pod on those claims: the project's image (or Rail's sandbox image) running `rail-runner`, copied in by an init container from the runner image into an `emptyDir`; its own Postgres beside it on the pod's loopback, which Rail waits on before using the sandbox |
| stop (idle) | deletes the pod, keeping the claims |
| end | deletes the pod and both claims |
| what is running | the namespace's pods labeled `railai.dev/sandbox`, which reconciling brings in line with the sandboxes |
| capacity | the allocatable CPUs and memory of the node pool's Ready, schedulable nodes, read at most every 30 seconds |

- **No root, no token, nothing mounted from anywhere else.** The pod runs as user 1000 with no privilege escalation, no capabilities and the runtime's seccomp profile, with `automountServiceAccountToken: false`. The runner, started as an ordinary user, runs every command as itself. Its env is what the Docker engine gives a runner: `RAIL_SANDBOX_URL` (the host's socket address) and `RAIL_SANDBOX_TOKEN`, a token made for the pod that Rail keeps only as its hash.
- **A browser when one is asked for.** A pod can't take a new container, so the sandbox's Chrome joins it as an ephemeral container from Rail's sandbox image, on the pod's loopback at port 9222 with the scratch folder read-only, as Docker's sidecar is. It goes with the pod. One that exits is replaced by another (`browser-2`, ...).
- **Its checkout comes from the task's repo.** A new disk is empty; the runner's `checkout` clones the task's branch over the socket, as on any new disk. Nothing of Rail's disk is copied in.
- **No shared toolchains.** The `rail-mise` volume is Docker's alone. A project's toolchain comes in its image.
- **CPU by weight, memory as used.** A pod asks for little CPU (the runner 250m, Postgres 100m) and sets no CPU limit, so it uses whatever CPU the other pods on its node leave idle, as a container on the Docker host does with its CpuShares. Memory can't be lent back, so the runner asks for what a sandbox uses: the host's memory per sandbox (4 GB by default) or its first command's reservation when that is more, and Postgres 256Mi. No memory limit is set either.
- **Admission.** Rail admits a command on the host only while the pool's CPUs and memory, less what running commands reserve, have room for it, so its own line, not the scheduler, holds work back. The pool doesn't autoscale, so its capacity is what it is. A pod that is not ready within `RAIL_K8S_READY_MS` (3 minutes; image pulls count) fails its command and is deleted. One stuck on its image (`ImagePullBackOff`, `InvalidImageName`) or whose init container failed fails at once.
- **Platforms.** A k8s host offers web only: its pods are Linux.

## 1. The node pool

Sandboxes get nodes of their own: a pool with a label they're held to and a taint that keeps everything else off. GKE labels each node with its pool's name (`cloud.google.com/gke-nodepool`) and its CPUs' architecture (`kubernetes.io/arch`). Workload Identity's metadata server keeps a pod from the node's own Google credentials.

```bash
gcloud container node-pools create rail-sandboxes --cluster <cluster> --zone <zone> --machine-type c4a-standard-16 --num-nodes <n> --no-enable-autoscaling --disk-type hyperdisk-balanced --node-taints railai.dev/sandboxes=true:NoSchedule --workload-metadata GKE_METADATA
```

The host's settings then name `cloud.google.com/gke-nodepool=rail-sandboxes` as its node pool, `railai.dev/sandboxes=true:NoSchedule` as its taint and `arm64` as its architecture. Every pod Rail makes carries the node selector, `kubernetes.io/arch: arm64` beside it, and tolerations of both the pool's taint and the `kubernetes.io/arch=arm64:NoSchedule` taint GKE puts on every Arm node (`docs/k8s/sandbox-pod.yaml` shows the pod in full). Capacity counts only the pool's nodes of that architecture. Resizing the pool by hand changes the host's capacity within 30 seconds.

**Arm.** On arm64, every image a pod runs needs a `linux/arm64` variant: the project's or Rail's sandbox image, the runner image, Postgres (`pgvector/pgvector` publishes one) and the browser, which is Rail's sandbox image (Debian's `chromium` is built for arm64). Rail's Dockerfile already builds `rail-runner` for `linux/arm64`.

**Disks.** C4A takes Hyperdisk only, not Persistent Disk, so the claims need a Hyperdisk storage class. Apply `docs/k8s/storageclass.yaml` (`hyperdisk-balanced`) and name it as the host's storage class. A Hyperdisk is zonal and binds in the zone of the first pod that uses it, so a sandbox's later pods must land in that zone: keep the pool in one zone.

```bash
kubectl apply -f docs/k8s/storageclass.yaml
```

The cluster must enforce NetworkPolicy: GKE Dataplane V2 does, or turn on network policy enforcement.

**GKE Sandbox (gVisor) is not used.** Rail doesn't set a `runtimeClassName`, and nothing here relies on gVisor. Google's GKE Sandbox pages (concepts and how-to, read in December 2026) list gVisor as "supported by most x86 CPUs, Arm architecture, and accelerator machine types", but name neither C4A nor Axion, give no minimum version for Arm, and mention only the Persistent Disk CSI driver for volumes, not Hyperdisk. gVisor also needs a pool of its own created with `--sandbox type=gvisor` on Container-Optimized OS, adds its own `sandbox.gke.io/runtime=gvisor:NoSchedule` taint, and doesn't support seccomp profiles (the pod's `RuntimeDefault` would be moot there); whether such a pool also takes a custom taint isn't stated. Before turning it on, try it on a small C4A pool with a Hyperdisk claim, an ephemeral container and Postgres, and then add the runtime class to the pod spec.

## 2. Rail's identity

Rail runs in the cluster, in the `rail` namespace, as the `rail` Kubernetes service account. Through Workload Identity that account stands for Rail's Google service account (`rail@PROJECT_ID.iam.gserviceaccount.com` in the manifests), so Goth, which asks the GKE metadata server, gets that account's access token. Rail sends it as the bearer token on every call to the cluster's API, at the cluster's own address (`KUBERNETES_SERVICE_HOST`) and trusting the CA in its pod's service account folder. No Kubernetes token or kubeconfig is kept anywhere, and Rail reaches GCS and Vertex as the same identity.

- The cluster has Workload Identity on (its workload pool is `PROJECT_ID.svc.id.goog`), and the node pool Rail's own pods run on uses the GKE metadata server (`--workload-metadata GKE_METADATA`).
- The Kubernetes service account may act as the Google one:

```bash
gcloud iam service-accounts add-iam-policy-binding rail@PROJECT_ID.iam.gserviceaccount.com --role roles/iam.workloadIdentityUser --member "serviceAccount:PROJECT_ID.svc.id.goog[rail/rail]"
```

- The Google service account can see the cluster, `roles/container.clusterViewer`. That grants nothing inside it; the cluster's RBAC does that, for the account's email:

```bash
gcloud projects add-iam-policy-binding PROJECT_ID --role roles/container.clusterViewer --member "serviceAccount:rail@PROJECT_ID.iam.gserviceaccount.com"
```

- Goth is on (it is in prod: `config :rail, :goth_enabled`). With it off, or with no token from the metadata server, the host's row says so and nothing is asked of the cluster.

`docs/k8s/rail.yaml` has the `rail` service account, annotated with the Google account, and the Service sandboxes dial Rail through (below). Rail's own Deployment is its own work; it runs its pods as that service account, labeled `app.kubernetes.io/name: rail`.

## 3. The namespace, Rail's access and the network policy

Put Rail's Google service account's email in `docs/k8s/rbac.yaml`, then apply:

```bash
kubectl apply -f docs/k8s/namespace.yaml -f docs/k8s/rbac.yaml -f docs/k8s/networkpolicy.yaml
```

- `namespace.yaml`: `rail-sandboxes`, held to Pod Security's restricted profile, whose default service account mounts no token.
- `rbac.yaml`: binds Rail's Google service account, as a `User`, to get, list, create and delete pods and PersistentVolumeClaims in `rail-sandboxes` and patch a pod's ephemeral containers there, and, outside it, only to get and list nodes.
- `networkpolicy.yaml`: lets a sandbox pod reach only Rail's socket (port 4001 of Rail's pods), the cluster's DNS, and the public internet. It blocks the rest of Rail (port 4000), the metadata server (`169.254.169.254`, with the rest of link-local), the cluster's and the VPC's private ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, Cloud SQL's among them) and IPv6's private ones. Nothing comes in. With NodeLocal DNSCache, add its address to the DNS rule.

## 4. Rail's socket

A sandbox's runner dials Rail on a listener of its own that serves `/sandbox/socket` and nothing else, as Docker sandboxes do on their network's gateway:

- `RAIL_SANDBOX_LISTEN_ADDRESSES=0.0.0.0` in Rail's pods: the listener takes port 4001 (`RAIL_SANDBOX_LISTEN_PORT`) on the pod's own addresses. It doesn't need Docker.
- The `rail-sandbox-socket` Service in `docs/k8s/rail.yaml` sends port 4001 to Rail's pods. Its address is the host's socket: `ws://rail-sandbox-socket.rail.svc.cluster.local:4001/sandbox/socket`.
- `RAIL_PRIVATE_NETWORKS` set to the cluster's pod range (`gcloud container clusters describe <cluster> --zone <zone> --format 'value(clusterIpv4Cidr)'`). Inside the cluster a runner keeps its pod's address on the way to Rail, so the socket lets it in on its own token, without Cloudflare. A sandbox on a k8s host is let in only from such a private peer, never through Access.

## 5. Images

The cluster pulls everything, so each image must be in a registry it can read (Artifact Registry, in the project that holds Rail's bucket; the nodes' service account needs `roles/artifactregistry.reader`).

- **Rail's sandbox image**, for a project with no image of its own and for every browser: `docker buildx build --platform linux/arm64 --target sandbox`, pushed.
- **The runner image**: `rail-runner` alone at `/rail-runner` on busybox, from the same commit Rail runs, so it speaks Rail's protocol. Build it for the pool's architecture (`linux/arm64` on C4A) and push it, tagged with the commit:

```bash
docker buildx build --platform linux/arm64 --target runner-image -t us-docker.pkg.dev/<project>/rail/rail-runner:$(git rev-parse --short HEAD) --push .
```

  After a deploy that changes the runner, push a new one and point the host at it, so its pods' runner and Rail speak the same protocol.
- **A project's own image** (its `sandbox_image`) is used as it is, so it must name a registry the cluster reads.
- **Postgres** is `RAIL_SANDBOX_POSTGRES_IMAGE` (`pgvector/pgvector:pg17-trixie`), from Docker Hub, which has an arm64 variant.

## 6. Adding the host

Settings › Hosts › Add host, engine k8s:

| Field | |
|---|---|
| Namespace | `rail-sandboxes` |
| Node pool | `cloud.google.com/gke-nodepool=rail-sandboxes` |
| Taint | `railai.dev/sandboxes=true:NoSchedule` |
| Architecture | `arm64` |
| Sandbox image | Rail's sandbox image, as pushed |
| Runner image | the runner image, as pushed |
| Rail's socket | `ws://rail-sandbox-socket.rail.svc.cluster.local:4001/sandbox/socket` |
| Storage class | `hyperdisk-balanced` (from `docs/k8s/storageclass.yaml`); empty takes the cluster's default, which is Persistent Disk and won't attach to C4A |
| Checkout disk, scratch disk | 50 and 10 GB by default |
| Memory | what each sandbox's pod asks the scheduler for, 4 GB by default |

The host connects privately and offers web. It has no control token: Rail drives the cluster it runs in through the API. Its row says "Answering" with the pool's CPUs, memory and node count once the cluster answers, and why when it doesn't. A web command that doesn't fit on Rail's own host then goes to the cluster.

## Testing

The engine's tests run against `RailTest.FakeKube`, a fake API server the suite stubs `Rail.Tools.Clients.Kube` with, which takes only Goth's (stubbed) token, with the CA in `test/fixtures/kube/`. Nothing in the suite reaches a real cluster.

## Left for later

- Rail's own Deployment in the cluster, and what moving it there takes beyond the k8s engine.
- Pre-pulling images on the pool's nodes, so a sandbox's first pod on a node doesn't wait for its image.
- Pushing the runner image from CI on each deploy.
- GKE Sandbox (gVisor), once tried on a C4A pool (see "The node pool").
