# Self-hosted CI runners

GitHub Actions jobs can run on runner pods in this cluster. A job selects them with `runs-on: offgrid-amd64`.
Every other job stays on GitHub-hosted runners. Setup and checks are in
[runbooks/18_ci_runners.md](runbooks/18_ci_runners.md).

**ARC** is GitHub's Actions Runner Controller. It registers a **runner scale set**, a pool of runners under one
`runs-on` label, and starts one pod per job.

## Components

| Component | App, namespace | What it does |
|---|---|---|
| ARC controller | `arc-controller`, `arc-systems`, wave 2 | Owns the ARC CRDs. Creates the listener and the runner pods |
| Listener | `arc-controller`, `arc-systems` | One pod per scale set. Long-polls GitHub for jobs and sets the runner count |
| Runner pods | `arc-runners`, `arc-runners`, wave 3 | One job each, then deleted. A runner container plus a privileged dind sidecar |
| Cache server | `arc-runners` | `falcondev-oss/github-actions-cache-server`. Serves `actions/cache` and `setup-*` caches inside the cluster |
| `registry-mirror` | `arc-runners` | Pull-through cache of Docker Hub. dind uses it for every Docker Hub pull |
| `ghcr-mirror` | `arc-runners` | Pull-through cache of `ghcr.io`. A job uses it by name |

## Sizes and placement

| What | Value |
|---|---|
| Runners | 1 idle, at most 6 |
| One runner pod | CPU request 500m, no CPU limit. Memory request 2Gi, limit 8Gi. Half each for the runner and dind |
| Work volume | 40Gi `longhorn-r1-strict-local` per pod |
| Cache volume | 25Gi `longhorn-r2-ephemeral`, cache capped at 20 GB, entries unused for 14 days deleted |
| Mirror volumes | 30Gi `longhorn-r2-ephemeral` each, images unpulled for 168h deleted |

## Decisions

- **D1. Image `ghcr.io/pontiki-ab/arc-runner`, public, amd64 only.** It adds `gh`, `make`, `gcc` and `zstd` to
  GitHub's runner image, and the cache patch of D3. Public, so no pull secret. It is not named
  `actions-runner`, because the deploy workflow then also rewrites the base image `ghcr.io/actions/actions-runner`.
- **D2. Renovate bumps the image and merges by itself.** The tags are a counter, so every bump is a major.
  GitHub stops sending jobs to a runner about 30 days behind its latest release.
- **D3. Cache patch on the runner binary.** The stock runner overwrites `ACTIONS_RESULTS_URL` with GitHub's cache
  URL. The image patches `Runner.Worker.dll` to write `ACTIONS_RESULTS_ORL` instead. So the pod's
  `ACTIONS_RESULTS_URL`, with its trailing slash, survives and points at the cache server.
- **D4. No runner self-update.** ARC registers every scale set with updates off, so the patch of D3 stays.
- **D5. Two apps.** The controller and its CRDs at wave 2. The scale set, cache, mirrors and GitHub App Secret at
  wave 3, in their own namespace.
- **D6. One cache server on SQLite and the filesystem.** One pod with one RWO volume and `Recreate`. A lost cache
  only makes the next jobs slower, so no backup and no second replica.
- **D7. Two CNCF distribution pull-through registries, `registry:3`.** One per upstream, each with its own volume.
  Anonymous pulls only, so only public images.
- **D8. One volume per pod.** One generic ephemeral volume holds the workspace, `/var/lib/docker` and `/tmp`, as
  the subPaths `work`, `docker` and `tmp`. `HOME` sits on it too. `fsGroup: 123`, the image's `docker` group,
  makes it writable for the runner. An init container creates `tmp` with mode 1777 and `HOME`. No job data lands
  on the node disk.
- **D9. At most 2 runners per node.** Topology spread with `maxSkew: 2`, `minDomains: 100` and `DoNotSchedule`.
  `minDomains` above the node count makes the global minimum 0, so `maxSkew` caps every node at 2.
- **D10. amd64 nodes only, no tolerations.** A node with a `NoSchedule` taint gets no runner.
- **D11. PriorityClass `preemptible` at -100.** The kubelet evicts runners first. Any app pod at 0 preempts them.
- **D12. StorageClass `longhorn-r1-strict-local`.** One replica on the pod's node, created after the pod has a
  node. See [05_storage.md](05_storage.md).
- **D13. Runner and dind get the same requests.** Containers that a job starts with `docker run` count against
  dind, not the runner.
- **D14. `.env` turns the runners on.** `ARC_GITHUB_CONFIG_URL` names the GitHub org or repo. Empty renders no
  runner, cache or mirror.
- **D15. Own alert for Pending runners.** See [Alerts](#alerts).
- **D16. A workflow opts in by its `runs-on` label.** A shared workflow can read the label from an org variable,
  limited to private repos.
- **D17. Label `offgrid-amd64`.** The scale set name is the `runs-on` label.
- **D18. Jobs reach any internet host, and nothing in the cluster except the cache and the mirrors.**
- **D19. No ARC metrics scrape.**
- **D20. A ghcr.io mirror next to the Docker Hub mirror.** dockerd's `--registry-mirror` covers Docker Hub only.
  Every job starts with an empty dind, so it pulls every image again. Renovate's image on ghcr.io is about
  1.5 GB, so 20 runs a night cost 30 GB of uplink without the mirror. Jobs pull
  `ghcr-mirror.arc-runners.svc:5000/<owner>/<image>` instead.

## Cost

- **A privileged pod is root on its node.** dind needs privileged mode, and a job controls dind. So any workflow
  that runs on these runners can take over the node it runs on. Only private repos of one org may use them. The
  org's runner group must exclude public repos.
- Each runner pod takes 40Gi of Longhorn room on its node. A node without room leaves the pod Pending.
- BuildKit ignores the dind mirror, so `docker buildx` pulls from the internet.

## Network policy

| Policy | Selects | Allows |
|---|---|---|
| `arc-controller` | the controller pod | out: DNS, API server, internet on 443 |
| `arc-listener` | the listener pods | out: DNS, API server, internet on 443 |
| `arc-runner` | runner pods | out: DNS, cache on 3000, mirrors on 5000, internet on any port |
| `actions-cache` | the cache server | in: runner pods on 3000. Out: DNS, internet on 443 |
| `registry-mirror` | both mirrors | in: runner pods on 5000. Out: DNS, internet on 443 |

## Alerts

Runner pods often wait a few minutes for a node. So:

- `pod-pending` skips runner pods.
- `pod-not-ready` skips Pending runner pods. A running runner pod that is not ready still alerts.
- `runner-pending` fires after 30 minutes Pending. Its description lists the two usual causes: every runner node
  holds 2 runners, or Longhorn has no room for the work volume.

All three match runner pods by `kube_pod_owner{owner_kind="EphemeralRunner"}`.
