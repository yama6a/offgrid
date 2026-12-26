# Runbook: CI runners

Why the runners are set up this way: [../18_ci_runners.md](../18_ci_runners.md).

## Set up

1. Create a GitHub App in the org: Settings, Developer settings, GitHub Apps, New GitHub App. Turn the webhook off.
   Give it these permissions:

   | Scale set registers with | Permissions |
   |---|---|
   | an org | Organization: Self-hosted runners, read and write. Repository: Metadata, read |
   | one repo | Repository: Administration, read and write. Metadata, read |

2. Install the App on the org. Note the App ID from the App page and the installation ID from the end of the
   installation URL. Generate a private key and download the `.pem` file.
3. In the org's runner group `Default`, keep public repos excluded: Settings, Actions, Runner groups.
4. Seal the three values into the arc-runners chart:

   ```bash
   kubectl create secret generic arc-github-app -n arc-runners --dry-run=client -o yaml \
       --from-literal=github_app_id=<app id> \
       --from-literal=github_app_installation_id=<installation id> \
       --from-file=github_app_private_key=<key>.pem \
     | kubeseal --controller-namespace sealed-secrets --controller-name sealed-secrets --format yaml \
     > argo_apps/platform/charts/03_arc_runners/templates/arc-github-app-sealedsecret.yaml
   ```

5. Set `ARC_GITHUB_CONFIG_URL` in `.env`, such as `https://github.com/my-org`. Then write the values:

   ```bash
   make configure-values
   ```

   Expected: `arc-runners enabled is true` and `arc-runners githubConfigUrl is https://github.com/my-org`.
6. Commit and push. Argo CD syncs nothing before the push.

## Verify

1. Check both apps:

   ```bash
   kubectl -n argocd get applications arc-controller arc-runners
   ```

   Expected: both `Synced` and `Healthy`.
2. Check the listener and the idle runner:

   ```bash
   kubectl -n arc-systems get pods
   kubectl -n arc-runners get autoscalingrunnersets,ephemeralrunners,pods,pvc -o wide
   ```

   Expected: one listener pod `Running`. One `EphemeralRunner` with its pod `Running` and a 40Gi
   `longhorn-r1-strict-local` PVC `Bound`. The cache server and both mirrors `Running`.
3. Open the org's Settings, Actions, Runners. Expected: the scale set `offgrid-amd64`, with one idle runner.

## Prove the cache

1. Run a workflow on `offgrid-amd64` that has an `actions/cache` or `setup-*` step with `cache:`. Run it twice.
2. Read the server's counters:

   ```bash
   kubectl -n arc-runners port-forward svc/actions-cache 3000:3000 &
   curl -s localhost:3000/metrics | grep -E '^cache_(requests_total|uploads_total)'
   ```

   Expected: both counters above 0. The second run's job log says `Cache restored from key: ...`.

## Prove the mirrors

1. Add a step to a job on `offgrid-amd64`:

   ```yaml
   - run: docker pull alpine:3 && docker pull ghcr-mirror.arc-runners.svc:5000/renovatebot/renovate:latest
   ```

2. List what each mirror holds:

   ```bash
   kubectl -n arc-runners port-forward svc/registry-mirror 5000:5000 &
   curl -s localhost:5000/v2/_catalog    # expect {"repositories":["library/alpine"]}
   kubectl -n arc-runners port-forward svc/ghcr-mirror 5001:5000 &
   curl -s localhost:5001/v2/_catalog    # expect {"repositories":["renovatebot/renovate"]}
   ```

## Move a workflow

1. Set `runs-on: offgrid-amd64` on the job. Only a private repo of the org can use it.
2. Pull ghcr.io images through `ghcr-mirror.arc-runners.svc:5000/<owner>/<image>`. Docker Hub pulls need no change.
3. Run the job and check its log for the runner name `offgrid-amd64-...`.

## Check for would-be drops

Cilium runs in audit mode. Before it enforces, look for audit verdicts from the two namespaces. In VictoriaLogs,
once per namespace:

```text
source:hubble | flow.source.namespace:arc-runners | verdict:AUDIT
source:hubble | flow.source.namespace:arc-systems | verdict:AUDIT
```

Expected: nothing. [01_networking.md](01_networking.md#find-would-be-drops-during-the-audit-rollout) has the
other ways.

## Roll back

1. Set `ARC_GITHUB_CONFIG_URL=""` in `.env` and run `make configure-values`. Expected:
   `arc-runners enabled is false`.
2. Set the workflows back to a GitHub-hosted `runs-on`.
3. Commit and push. The controller deletes the runners and the scale set's GitHub registration.

To remove ARC completely, delete the `arc-runners` app first and the `arc-controller` app in a later commit. The
controller removes the finalizers of the scale set. Without it, the delete hangs.

## Troubleshooting

- **The runner pod stays in `Init`.** The dind startup probe fails. Read dind's log:

  ```bash
  kubectl -n arc-runners logs <pod> -c dind
  ```

- **A job fails with `Cannot connect to the Docker daemon`.** dind stopped. The same log says why. An OOM kill
  shows as `OOMKilled` in `kubectl -n arc-runners describe pod <pod>`, and the containers of the job count
  against dind's 4Gi.
- **The pod stays Pending with `didn't match pod topology spread constraints`.** Every runner node holds 2
  runners. Expected while a runner node is down. Jobs queue until a runner ends.
- **The pod stays `ContainerCreating` with `FailedAttachVolume`, or the PVC stays Pending.** Longhorn has no room
  for the 40Gi strict-local replica on the pod's node. Check the free room per node:

  ```bash
  kubectl -n longhorn-system get nodes.longhorn.io
  kubectl -n longhorn-system get volumes.longhorn.io | grep -v attached
  ```

  Delete the pod. ARC creates a new one, and the scheduler may pick another node.
- **Caches go to GitHub, not to the cache server.** The counters of "Prove the cache" stay at 0. The runner image
  lost its patch, or `ACTIONS_RESULTS_URL` lacks the trailing slash. Check the runner's environment:

  ```bash
  kubectl -n arc-runners exec <pod> -c runner -- printenv ACTIONS_RESULTS_URL
  ```
