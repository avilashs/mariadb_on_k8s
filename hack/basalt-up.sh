#!/usr/bin/env bash
# Installs Basalt, the ClickHouse service (avilashs/clickhouse_as_service), on the cluster of ENV: the Altinity operator,
# Envoy Gateway, the placement and security policies, then the control plane, agent and auditor (charts/basalt).
#
#   ENV=aks-rehearsal REGISTRY_SERVER=... PROJECTS="demo" hack/basalt-up.sh
#
# Needs: the platform and an instance basalt-db (environments/$ENV/instances/basalt-db.yaml, owner basalt), the images
# (hack/build-basalt.sh --push), and nodes labelled for Basalt (below). Basalt's own deploy/cell manifests are taken from
# the commit pinned in versions.yaml (hack/build-basalt.sh checks it out into .cache/basalt/src).
#
# Node layout. Basalt places its pieces by the label basalt.io/pool:
#   control  its control plane, the agent, the gateway and every cluster's three Keeper pods (one per node, one per
#            zone): label one node in each of three zones. Keeper tolerates only Basalt's own taint, so a node that
#            carries another taint cannot host it.
#   free     the nodes that dedicated ClickHouse clusters take, one at a time, tainted basalt.io/pool=free:NoSchedule.
#            Create these as an extra node pool (Azure: see docs/basalt.md).
# CONTROL_NODES (space separated) are labelled control here; RELAX_TAINT_NODES have the platform's database taint removed
# so Keeper can run on them (a rehearsal shortcut: on a real cluster give Basalt its own control pool).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=hack/lib.sh
source "${ROOT}/hack/lib.sh"
: "${ENV:?set ENV}"
context="$(yq -r '.kubeContext' "${ROOT}/environments/${ENV}/platform.yaml")"
ns=basalt-system
src="${ROOT}/.cache/basalt/src"
projects="${PROJECTS:-demo}"
reg="${REGISTRY_SERVER:+${REGISTRY_SERVER}/}"
kc() { kubectl --context "${context}" "$@"; }
[[ -d "${src}/deploy/cell" ]] || { echo "run hack/build-basalt.sh first (it checks the pinned source out)" >&2; exit 1; }

log "nodes"
for n in ${CONTROL_NODES:-}; do kc label node "${n}" basalt.io/pool=control --overwrite >/dev/null; done
for n in ${RELAX_TAINT_NODES:-}; do kc taint node "${n}" workload=database:NoSchedule- >/dev/null 2>&1 || true; done
[[ "$(kc get nodes -l basalt.io/pool=control --no-headers | wc -l)" -ge 3 ]] || { echo "label three nodes (three zones) basalt.io/pool=control: CONTROL_NODES" >&2; exit 1; }
[[ "$(kc get nodes -l basalt.io/pool=free --no-headers | wc -l)" -ge 1 ]] || { echo "no node is labelled basalt.io/pool=free: create the free pool" >&2; exit 1; }

kc get namespace "${ns}" >/dev/null 2>&1 || kc create namespace "${ns}" >/dev/null
[[ -z "${REGISTRY_SERVER:-}" ]] || CONTEXT="${context}" "${ROOT}/scripts/ensure-registry-secret.sh" "${ns}" >/dev/null

log "the Altinity ClickHouse operator"
if [[ "$(kc -n kube-system get secret clickhouse-operator -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)" != "" ]] ; then :; else
  kc -n kube-system create secret generic clickhouse-operator --from-literal=username=clickhouse_operator \
    --from-literal=password="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" >/dev/null
fi
if ! kc apply --server-side -k "${src}/deploy/cell/altinity-operator" >/dev/null 2>&1; then
  kc wait --for condition=established --timeout=60s crd/clickhouseoperatorconfigurations.clickhouse.altinity.com crd/clickhouseinstallations.clickhouse.altinity.com >/dev/null
  kc apply --server-side -k "${src}/deploy/cell/altinity-operator" >/dev/null
fi
kc -n kube-system rollout status deploy/clickhouse-operator --timeout=240s >/dev/null

log "Envoy Gateway"
chart="${ROOT}/.cache/basalt/gateway-helm-v1.5.0.tgz"
[[ -f "${chart}" ]] || helm pull oci://docker.io/envoyproxy/gateway-helm --version v1.5.0 -d "${ROOT}/.cache/basalt" >/dev/null
helm --kube-context "${context}" upgrade --install eg "${chart}" -n envoy-gateway-system --create-namespace \
  -f "${src}/deploy/cell/envoy-gateway/values.yaml" --wait --timeout 6m >/dev/null
kc apply -f "${src}/deploy/cell/envoy-gateway/gateway.yaml" >/dev/null
kc -n "${ns}" wait gateway/shared --for=condition=Programmed --timeout=240s >/dev/null

log "placement and security policies"
kc apply -f "${src}/deploy/cell/policies/placement.yaml" -f "${src}/deploy/cell/policies/security.yaml" >/dev/null

log "secrets"
if ! kc -n "${ns}" get secret basalt-control >/dev/null 2>&1; then
  pw="$(kc -n db-basalt-db get secret basalt-db-basalt-credentials -o jsonpath='{.data.password}' | base64 -d)"
  agent_token="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  pairs=""; ctoks=()
  for p in ${projects}; do
    t="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"; pairs="${pairs:+${pairs},}${p}:${t}"; ctoks+=(--from-literal="${p}=${t}")
  done
  kc -n "${ns}" create secret generic basalt-control \
    --from-literal=BASALT_PG_DSN="postgres://basalt:${pw}@basalt-db-rw.db-basalt-db.svc:5432/basalt?sslmode=require" \
    --from-literal=BASALT_API_TOKENS="${pairs}" --from-literal=BASALT_CELL_AGENT_TOKEN="${agent_token}" >/dev/null
  kc -n "${ns}" create secret generic basalt-agent --from-literal=token="${agent_token}" \
    --from-literal=controlPlaneUrl="http://basalt-control.${ns}.svc:8080" >/dev/null
  kc -n "${ns}" create secret generic basalt-client-tokens "${ctoks[@]}" >/dev/null
  log "created the Basalt tokens (kubectl -n ${ns} get secret basalt-client-tokens)"
fi

log "the control plane"
pull="[]"; [[ -z "${REGISTRY_SERVER:-}" ]] || pull='["dbaas-registry"]'
helm --kube-context "${context}" upgrade --install basalt "${ROOT}/charts/basalt" -n "${ns}" --wait --timeout 8m \
  --set "controlImage=${reg}basalt-control:dev" --set "cellImage=${reg}basalt-cell:dev" --set imagePullPolicy=Always \
  --set-json "imagePullSecrets=${pull}" --set "dedicatedNodes=$(kc get nodes -l basalt.io/pool=free --no-headers | wc -l)" \
  ${BASALT_STORAGE_CLASS:+--set storageClass=${BASALT_STORAGE_CLASS}}
log "Basalt is up: kubectl -n ${ns} port-forward svc/basalt-control 8081:8080"
