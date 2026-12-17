#!/usr/bin/env bash
# Installs the DBaaS catalog (charts/dbaas-catalog) for ENV: its namespace, a token per project (created once, kept in
# the Secret dbaas-catalog-client-tokens for whoever hands them out), the pull secret, and the release.
#
#   ENV=aks-rehearsal PROJECTS="demo rival" REGISTRY_SERVER=... hack/dbaas-catalog-up.sh
#
# Images: hack/build-installer.sh builds dbaas/installer:dev and dbaas/dbaas-catalog:dev. Set CATALOG_REGISTRY to the
# registry they were pushed to (default: REGISTRY_SERVER, else the local names).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=hack/lib.sh
source "${ROOT}/hack/lib.sh"
: "${ENV:?set ENV}"
context="$(yq -r '.kubeContext' "${ROOT}/environments/${ENV}/platform.yaml")"
ns="${CATALOG_NAMESPACE:-dbaas-catalog}"
projects="${PROJECTS:-demo}"
reg="${CATALOG_REGISTRY:-${REGISTRY_SERVER:-}}"
prefix="${reg:+${reg}/}"
kc() { kubectl --context "${context}" "$@"; }

kc get namespace "${ns}" >/dev/null 2>&1 || kc create namespace "${ns}" >/dev/null
if [[ -n "${REGISTRY_SERVER:-}" ]]; then
  CONTEXT="${context}" "${ROOT}/scripts/ensure-registry-secret.sh" "${ns}" >/dev/null
fi
if ! kc -n "${ns}" get secret dbaas-catalog-tokens >/dev/null 2>&1; then
  pairs=""
  args=()
  for p in ${projects}; do
    t="dbc_$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')"
    pairs="${pairs:+${pairs},}${p}:${t}"
    args+=(--from-literal="${p}=${t}")
  done
  kc -n "${ns}" create secret generic dbaas-catalog-client-tokens "${args[@]}" >/dev/null
  kc -n "${ns}" create secret generic dbaas-catalog-tokens --from-literal=CATALOG_TOKENS="${pairs}" --from-literal=BASALT_TOKENS="${BASALT_TOKENS:-}" >/dev/null
  log "created the project tokens (kubectl -n ${ns} get secret dbaas-catalog-client-tokens)"
fi
pull="[]"
[[ -n "${REGISTRY_SERVER:-}" ]] && pull='["dbaas-registry"]'
helm --kube-context "${context}" upgrade --install dbaas-catalog "${ROOT}/charts/dbaas-catalog" -n "${ns}" --wait --timeout 5m \
  --set "image=${prefix}dbaas-catalog:dev" --set "installerImage=${prefix}installer:dev" --set imagePullPolicy=Always \
  --set-json "imagePullSecrets=${pull}" --set "env=${ENV}" --set "canaryImage=${CANARY_IMAGE:-}" \
  --set "basalt.url=${BASALT_URL:-}" --set "observe=${CATALOG_OBSERVE:-false}" ${NODE_CLASS:+--set nodeClass=${NODE_CLASS}}
log "the catalog is up: kubectl -n ${ns} port-forward svc/dbaas-catalog 8080:80"
