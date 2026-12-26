#!/usr/bin/env bash
# Generates and seals the key that Envoy's CrowdSec bouncer logs in to LAPI with. A human supplies no value.
# Not part of 05_crowdsec_secrets.sh, because LAPI keeps the first key it got. A new key needs a step by hand.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

# ---- knobs ----
CSB_VALUES="${PLATFORM_CHARTS}/04_crowdsec_bouncer/values.yaml" # names the Secret and its key
SEAL_NS="crowdsec"

# ---- state ----
SEAL_NAME="" # set by read_secret_ref
API_KEY=""
SEALED_OUT=""

# ---- functions ----

check_prerequisites() {
  say "prerequisites"
  require kubeseal kubectl yq openssl
  use_kubeconfig
  [ -f "$CSB_VALUES" ] || die "missing ${CSB_VALUES}. The 04_crowdsec_bouncer chart ships it."
  assert_api
  assert_sealed_secrets_ready
  ok "kubeseal, kubectl, yq and openssl present. API and sealed-secrets controller reachable."
}

# The Secret lives in 03_crowdsec, because LAPI does not start without it and the bouncer app can be deleted alone.
read_secret_ref() {
  say "reading the Secret name and key from ${CSB_VALUES}"
  SEAL_NAME="$(yq -r '.apiKeySecret.name' "$CSB_VALUES")"
  API_KEY="$(yq -r '.apiKeySecret.key' "$CSB_VALUES")"
  for v in "$SEAL_NAME" "$API_KEY"; do
    [ -n "$v" ] && [ "$v" != "null" ] || die "could not read .apiKeySecret from ${CSB_VALUES}"
  done
  SEALED_OUT="${PLATFORM_CHARTS}/03_crowdsec/templates/${SEAL_NAME}-sealedsecret.yaml"
  ok "seal ${SEAL_NAME}/${SEAL_NS}, key ${API_KEY}"
}

seal_key() {
  say "sealing a new bouncer key into ${SEALED_OUT#"${REPO_ROOT}/"}"
  seal_secret "$SEAL_NAME" "$SEAL_NS" "$SEALED_OUT" "${API_KEY}=$(openssl rand -hex 32)"
}

print_result() {
  if [ "$FAIL" -ne 0 ]; then
    echo "Something failed. See above. Fix it and run this script again."
    return 0
  fi
  cat << EOF

Next:
  - If the bouncer already runs, delete its old key from LAPI before you push. Until then LAPI rejects the new one:
      kubectl -n crowdsec exec deploy/crowdsec-lapi -c crowdsec-lapi -- cscli bouncers delete envoy
  - git add -A && git commit && git push   # Reloader restarts LAPI and the bouncer
  - Watch: kubectl -n crowdsec get pods    # both crowdsec-bouncer pods become Ready
EOF
}

# ---- main ----

check_prerequisites
read_secret_ref
seal_key

summary
print_result
[ "$FAIL" -eq 0 ]
