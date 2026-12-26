# Edge protection

CrowdSec reads the Envoy access log and finds scanners and abusive IPs. The bouncer answers Envoy for every
request: 403 for a banned IP, pass for the rest. CrowdSec runs in audit mode. It records each ban it would make as
simulated, and the bouncer never gets those, so nothing blocks.

How to read alerts, unban an IP, pause the blocking and check the allowlist: [runbooks/16_edge_protection.md](runbooks/16_edge_protection.md).

| | |
|---|---|
| Apps | `crowdsec`, wave 3, and `crowdsec-bouncer`, wave 4. Both in namespace `crowdsec` |
| Charts | `argo_apps/platform/charts/03_crowdsec/` wraps `crowdsec` from `https://crowdsecurity.github.io/helm-charts`. `04_crowdsec_bouncer/` has its own templates |
| Workloads | the agent, which parses and detects. LAPI (local API), which stores alerts and decisions in SQLite. The bouncer, which holds a copy of the bans in memory. |

## Decisions

- **CrowdSec,** because it ships maintained HTTP scenarios, such as sensitive-file probing and admin-panel scans,
  and a bouncer for Envoy exists. A home-grown rule set would need the same scenarios written and kept current.
- **The agent reads Envoy through the Kubernetes API,** with the `kubernetes` acquisition. It needs a Role with
  `get`, `list` and `watch` on pods and `get` on `pods/log` in `envoy-gateway-system`, and no hostPath. Envoy
  writes JSON to stdout, and no hub parser reads that format, so `files/parsers/` holds a local one.
- **The agent trusts the client IP Envoy picked.** `downstream_remote_address` holds the IP that the `client-ip`
  ClientTrafficPolicy in `03_gateway` takes from `X-Forwarded-For`, and only from a Cloudflare peer. See
  [04_ingress.md](04_ingress.md#client-ip).
- **Global scope.** Detection and bans cover every host the same way. A host that trips a scenario on purpose
  gets a global whitelist entry, not a per-host setting.
- **Simulation and no blocklist pull during the audit.** `simulation: true` stores every decision as simulated,
  and LAPI never hands a simulated decision to a bouncer. Community blocklist decisions are never simulated, so
  both pulls stay off until blocking starts.
- **No signal sharing.** `online_client.sharing: false` keeps every visitor IP in the cluster, so the privacy
  pages of the sites do not name CrowdSec. The community blocklist needs sharing. Turning it on means naming
  CrowdSec SAS on every site's privacy page first.
- **SQLite on `longhorn-r2-retained-with-backups`.** One LAPI replica writes the database, and the volume backups
  are its only copy. Both PVCs carry `Prune=false,Delete=false`.
- **The LAPI secrets are sealed, not chart-generated.** The chart generates them with Helm `lookup`, which Argo CD
  cannot run, so every sync would roll new ones. `make configure-crowdsec` generates and seals them.
- **Each alert with a ban is also one JSON line in the LAPI log.** The `alerts_to_log` notification writes it
  with the AS owner, which the plain LAPI log line lacks. The Grafana dashboard reads these lines. No reverse DNS:
  a PTR lookup would tell the scanner's network that we looked it up.
- **Answered Next.js prefetches count as static.** Next.js fetches each visible link with a `?_rsc=` request.
  `http-crawl-non_statics` fires at 40 distinct non-static paths per IP and host, so one visitor who scrolls a
  long page trips it. The local parser `nextjs-rsc` marks a `?_rsc=` request with status 200 or 304 as static.
  A 404 stays non-static, so a scanner cannot hide its probes behind the parameter.
- **The chart's acquisition list holds a placeholder.** The chart refuses to render without one, and its schema
  has no `kubernetes` source. The real acquisition is `files/acquis-envoy.yaml`.

## The bouncer

- **`kdwils/envoy-proxy-crowdsec-bouncer`,** because it is the only maintained CrowdSec bouncer for Envoy. Its README
  says it is not tested in production. Fail-open below limits what a bug in it can break.
- **Its own Argo CD app,** so deleting one Application stops all blocking and leaves the detection running.
- **One SecurityPolicy for every Gateway.** `crowdsec` in namespace `gateway` selects all Gateways, so a new host is
  covered without a change in its chart.
- **A SecurityPolicy on a route needs `mergeType: StrategicMerge`.** Without it, that policy replaces `crowdsec` on its
  hosts, and nothing reports it. The SSO policies set it. Envoy asks the bouncer before it sends anyone to Google.
- **The bouncer finds the client IP itself.** It walks `X-Forwarded-For` from the right, skips the Cloudflare ranges
  and takes the first other IP. Envoy always appends the address it got the connection from, so a client can forge
  only entries further left. The result is the same IP that Envoy logs and CrowdSec bans.
- **`trustedProxyCIDRs` exists twice,** here and in `03_gateway`. Helm charts cannot share values. Change both together.
- **A request the bouncer blocked never counts towards a new ban.** The `never-ban` parser drops it. Otherwise a
  visitor who reloads the 403 page would keep their own ban alive.
- **The key is a Secret of `03_crowdsec`,** because LAPI does not start without it and the bouncer app can go alone.

## Who is never banned

Three layers in CrowdSec, from earliest to latest. The bouncer adds a fourth: it always lets `neverBlock` in its
`values.yaml` through, even with a ban added by hand.

| Layer | Where | Covers |
|---|---|---|
| `local/never-ban` parser | `templates/agent-files-configmap.yaml` | private ranges and the other CIDRs in `neverBan.cidrs`, the own public IP (`PUBLIC_EGRESS_IP` in `.env`), the CCBot user agent |
| hub whitelists | collection `crowdsecurity/whitelist-good-actors` | Google and Bing by reverse DNS, CDNs, public DNS resolvers |
| centralized allowlist `crawlers` | LAPI, loaded by the `crawler-allowlist` sidecar | the published IPs of the crawlers below |

- **The allowlist covers search, AI and link-preview crawlers that publish their IPs:** Google (4 lists), Bing,
  Apple, DuckDuckGo, OpenAI (3), Anthropic, Perplexity (2), Common Crawl and Amazon (3 HTML pages). Meta
  publishes no list, so its network AS32934 from RIPEstat stands in. The sources are in
  `files/crawler-allowlist.sh`.
- **Other bots are treated like any visitor.** Bytespider, PetalBot and SEO tools such as SemrushBot are not on
  the list.
- **The refresh is a sidecar in the LAPI pod, not a CronJob.** `cscli allowlists` writes to the SQLite file
  directly and refuses to run off the LAPI pod. LAPI has no API to write an allowlist. The sidecar runs at start
  and every 24h, and needs no `pods/exec`. A failed run logs a line and tries again after 1h. It fires no
  job-failed alert.
- **A failed source keeps its old entries.** Each entry's comment names its source, so one broken URL removes
  nothing. Each run removes the IPs that no source lists any more.
- **A prefix shorter than /8 (IPv4) or /16 (IPv6) is dropped,** so a broken or hijacked source cannot allowlist a
  large part of the internet.

## Fail-open

A broken CrowdSec must not block a visitor.

| Failure | Result |
|---|---|
| No bouncer pod runs | Every request passes |
| The bouncer takes longer than 200ms (`authTimeout`) | That request passes after 200ms |
| The bouncer restarts while LAPI is down | Every request passes until LAPI is back. The pod is not Ready without a full copy of the bans |
| LAPI is down and the bouncer keeps running | The known bans stay, even past their end. No new ban arrives. Accepted, because the bouncer has no setting to drop them |
| The `crowdsec-bouncer` app is deleted | Every request passes, and the SSO still works |

Visitors notice none of these, so the Grafana alert `CrowdSec does not block` watches Envoy's count of unchecked
requests.
