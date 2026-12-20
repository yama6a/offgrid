#!/usr/bin/env bash
# Seals the GitHub tokens from .env into the gha-status-exporter namespace, one Secret key per owner.
# The Deployment of each owner reads the key named after that owner.
# Sealing needs the live sealed-secrets controller, and 04_values.sh runs before ArgoCD exists.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

# ---- knobs ----
GHS_VALUES="${PLATFORM_CHARTS}/05_gha_status_exporter/values.yaml" # holds the Secret name and the owner list
GHS_CHART="${PLATFORM_CHARTS}/05_gha_status_exporter"
SEALED_OUT="${GHS_CHART}/templates/gha-status-exporter-token-sealedsecret.yaml" # the sealed tokens, committed
SEAL_NS="gha-status-exporter"                                                   # the Deployments read their Secret here

# ---- state ----
SEAL_NAME="" # set by read_secret_ref

# ---- functions ----

# Empty tokens seal nothing. The stale sealed file goes too, or ArgoCD keeps its Secret.
handle_disabled() {
  [ -n "${GHA_STATUS_TOKENS_SECRET}" ] && return 0
  say "GHA_STATUS_TOKENS_SECRET is empty in .env. No token is sealed."
  if [ -f "$SEALED_OUT" ]; then
    rm -f "$SEALED_OUT" && ok "removed stale $(basename "$SEALED_OUT")" || bad "failed to remove ${SEALED_OUT}"
  else
    ok "no sealed token to clean up"
  fi
  summary
  exit 0
}

check_prerequisites() {
  say "prerequisites"
  require kubeseal kubectl yq
  use_kubeconfig
  [ -f "$GHS_VALUES" ] || die "missing ${GHS_VALUES}. The 05_gha_status_exporter chart ships it."
  assert_gha_status_tokens
  assert_api
  assert_sealed_secrets_ready
  ok "kubeseal, kubectl and yq present. API and sealed-secrets controller reachable."
}

# The chart values name the Secret, so the Deployments and this Secret always agree.
read_secret_ref() {
  say "reading the token Secret name from ${GHS_VALUES}"
  SEAL_NAME="$(yq -r '."gha-status-exporter".token.secretName' "$GHS_VALUES" 2> /dev/null)"
  [ -n "$SEAL_NAME" ] && [ "$SEAL_NAME" != "null" ] || die "could not read .gha-status-exporter.token.secretName from ${GHS_VALUES}"
  ok "seal ${SEAL_NAME}/${SEAL_NS}, keys ${GHA_STATUS_OWNERS}"
}

# A Deployment whose owner has no key never starts, so the owners in the values must match .env.
check_owners_written() {
  local written
  written="$(yq -r '."gha-status-exporter".owners | join(" ")' "$GHS_VALUES" 2> /dev/null)"
  if [ "$written" = "$GHA_STATUS_OWNERS" ]; then
    ok "the chart values list the same owners as .env"
  else
    warn "the chart values list owners '${written}', .env has '${GHA_STATUS_OWNERS}'. Run make configure-values."
  fi
}

seal_tokens() {
  local pairs
  say "sealing the GitHub tokens into ${SEALED_OUT}"
  read -r -a pairs <<< "$GHA_STATUS_TOKENS_SECRET"
  seal_secret "$SEAL_NAME" "$SEAL_NS" "$SEALED_OUT" "${pairs[@]}"
}

print_result() {
  if [ "$FAIL" -ne 0 ]; then
    echo "Something failed. See above. Fix it and run this script again."
    return 0
  fi
  cat << EOF
GitHub tokens sealed into ${SEALED_OUT#"${REPO_ROOT}/"}

Next:
  - git add -A && git commit && git push   # the wave-5 gha-status-exporter app unseals it into its namespace
  - Reloader restarts the exporter pods when the Secret changes. Watch:
      kubectl -n gha-status-exporter get pods   # expect one pod per owner, each 1/1 Running
  - run this script again to rotate a token or to add an owner.
EOF
}

# ---- main ----

handle_disabled
check_prerequisites
read_secret_ref
check_owners_written
seal_tokens

summary
print_result
[ "$FAIL" -eq 0 ]
