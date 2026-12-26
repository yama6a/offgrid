# Runbook: edge protection

Why CrowdSec runs this way: [../16_edge_protection.md](../16_edge_protection.md).

The Grafana dashboard `CrowdSec` (uid `crowdsec`) shows the bans per scenario and per IP, the parser
health and the allowlist refreshes. Click an IP in its table to list that IP's Envoy requests, or to open them in
Explore. The steps below read the same data at the source.

Alerts, decisions and allowlists live in LAPI. Parsing, scenarios and the simulation setting live in the agent.

```bash
LAPI="kubectl -n crowdsec exec deploy/crowdsec-lapi -c crowdsec-lapi --"
AGENT="kubectl -n crowdsec exec deploy/crowdsec-agent -c crowdsec-agent --"
```

Never run `cscli alerts list` with `--limit 0` and a range of several days. LAPI and `cscli` share one memory limit,
and the kernel kills both. For a long range, query VictoriaLogs for `crowdsec_alert:ban` instead.

## Install

1. Generate and seal the LAPI secrets, then commit and push. Each run rotates both values.

   ```bash
   make configure-crowdsec
   ```

   Expected: `[PASS] encryptedData has csLapiSecret` and `[PASS] encryptedData has registrationToken`. Until
   the Secret exists, the LAPI and agent pods wait in `CreateContainerConfigError`.

2. Generate and seal the bouncer key.

   ```bash
   make configure-crowdsec-bouncer
   ```

   Expected: `[PASS] encryptedData has apiKey`. LAPI does not start without this Secret.

3. Set `PUBLIC_EGRESS_IP` in `.env`, run `make configure-values`, then commit and push.

## Check that it works

1. Check that the agent reads and parses the Envoy lines.

   ```bash
   $AGENT cscli metrics show acquisition parsers
   ```

   Expected: a `kubernetes:envoy-gateway-system/<pod>/envoy` row with lines read and parsed. A few unparsed
   lines are normal. They are Envoy lines with an empty host, such as HTTP codec errors.

2. Check that simulation is off.

   ```bash
   $AGENT cscli simulation status
   ```

   Expected: `global simulation: disabled`.

3. List the alerts of the last 24 hours.

   ```bash
   $LAPI cscli alerts list --since 24h
   ```

   Expected: decisions show `ban`. `(simul)ban` means that simulation is on. No alert names a private IP, the own public IP or a crawler IP.

4. Read one alert with its events.

   ```bash
   $LAPI cscli alerts inspect <id> -d
   ```

5. List the bans in effect.

   ```bash
   $LAPI cscli decisions list
   ```

   Expected: one row per banned IP, or `No active decisions` when nobody is banned.

6. Check that the bouncer reads from LAPI.

   ```bash
   $LAPI cscli bouncers list
   ```

   Expected: `envoy` and one `envoy@<pod IP>` per further pod, each with a `Last API pull` under a minute old. An IP
   of a pod that is gone stays in the list.

7. Check that every Gateway and SSO policy is in effect.

   ```bash
   kubectl -n gateway get securitypolicy -o json | jq -r '.items[] | .metadata.name as $n
     | .status.ancestors[].conditions[] | [$n, .type, .status, .message] | @tsv' | sort -u
   ```

   Expected: `Accepted True` for each policy, and `Merged with policy gateway/crowdsec` for each `sso-` policy. The
   word `Overridden` on `crowdsec` means that a route policy lacks `mergeType: StrategicMerge`.

## Unban an IP

1. Find out why it is banned.

   ```bash
   $LAPI cscli decisions list --ip <ip>
   ```

2. Delete the ban. The bouncer drops it within 10 seconds.

   ```bash
   $LAPI cscli decisions delete --ip <ip>
   ```

   Expected: `1 decision(s) deleted`.

3. If the IP must never be banned again, follow [Whitelist a noisy host or client](#whitelist-a-noisy-host-or-client).

## Pause the blocking

| Way | Effect |
|---|---|
| Delete all bans: `$LAPI cscli decisions delete --all` | Stops blocking within 10 seconds. New bans block again |
| Remove `apps/templates/04_crowdsec_bouncer.yaml` in a commit | Stops all blocking after the sync. CrowdSec keeps detecting |
| Set `simulation: true` in `03_crowdsec/values.yaml` in a commit | New bans no longer block. The bans that exist stay until they end, so delete them too |

Scaling the bouncer to 0 by hand does not hold. Argo CD scales it back up.

## Rotate the bouncer key

LAPI keeps the first key it got for a bouncer name, so the old one must go first.

1. Generate and seal a new key, and commit it.

   ```bash
   make configure-crowdsec-bouncer
   ```

2. Delete the old key. The running pods keep their bans.

   ```bash
   $LAPI cscli bouncers delete envoy
   ```

   Expected: `bouncer 'envoy' deleted successfully`.

3. Push right after that. Reloader restarts LAPI, which registers the new key, and then the bouncer.

4. Check that the new key works.

   ```bash
   $LAPI cscli bouncers list
   ```

   Expected: `envoy` with a fresh `Last API pull`. The bouncer log line `access forbidden` means that LAPI started
   before step 2. Repeat step 2 and run `kubectl -n crowdsec rollout restart deploy/crowdsec-lapi`.

## Check the crawler allowlist

1. Show the allowlist with each entry's source.

   ```bash
   $LAPI cscli allowlists inspect crawlers
   ```

   Expected: several thousand entries. The comment names the source, such as `google-common` or `meta`.

2. Check one IP.

   ```bash
   $LAPI cscli allowlists check <ip>
   ```

   Expected for a crawler IP: `<ip> is allowlisted by item <cidr> from crawlers (<source>)`.

3. Read the sidecar's last run.

   ```bash
   kubectl -n crowdsec logs deploy/crowdsec-lapi -c crawler-allowlist --tail=25
   ```

   Expected: one line per source with its prefix count, then `done: <n> entries, ... 0 failures`. A failed
   source logs `download failed or empty, keeping its <n> entries`.

## Refresh the allowlist now

```bash
make crowdsec-allowlist
```

Expected: the same lines as the sidecar log, and `[PASS] every source loaded`.

## Find out why a line did or did not trigger

1. Copy one raw Envoy line into a file in the agent pod.

   ```bash
   kubectl -n envoy-gateway-system logs <envoy pod> -c envoy --tail=1 > /tmp/line.log
   kubectl -n crowdsec cp /tmp/line.log "$(kubectl -n crowdsec get pod -l type=agent -o name | cut -d/ -f2)":/tmp/line.log -c crowdsec-agent
   ```

2. Run it through the parsers and scenarios.

   ```bash
   $AGENT cscli explain --file /tmp/line.log --type envoy -v
   ```

   Expected: `local/envoy-gateway-json` succeeds and sets `source_ip`. A whitelisted line stops at
   `local/never-ban` or a hub whitelist.

## Whitelist a noisy host or client

Add a client IP or range to `neverBan.cidrs` in `argo_apps/platform/charts/03_crowdsec/values.yaml` and to
`neverBlock.cidrs` in `argo_apps/platform/charts/04_crowdsec_bouncer/values.yaml`. Add any other
rule as an `expression` in the `never-ban.yaml` key of `templates/agent-files-configmap.yaml`. Push. Reloader
restarts the agent when the ConfigMap changes.
