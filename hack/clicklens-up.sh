#!/usr/bin/env bash
# Installs ClickLens (observability on ClickHouse, avilashs/ClickLens) on the cluster of ENV, in the reduced profile of
# environments/<env>/clicklens/. It is ClickLens's deploy/aks/install.sh without Terraform, Azure storage, workload
# identity and the Azure ACR build: the operators, the secrets, the ClickStack release, then the ClickLens release.
#
#   ENV=aks-rehearsal REGISTRY_SERVER=... hack/clicklens-up.sh
#
# Needs: hack/build-clicklens.sh --push (the ops image and the pinned source), nodes labelled clicklens.io/pool=apps (the
# gateway, writer, Kafka, HyperDX, MongoDB, Keeper) and =clickhouse (one node for the ClickHouse server).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=hack/lib.sh
source "${ROOT}/hack/lib.sh"
: "${ENV:?set ENV}"
context="$(yq -r '.kubeContext' "${ROOT}/environments/${ENV}/platform.yaml")"
src="${ROOT}/.cache/clicklens/src"
vals="${ROOT}/environments/${ENV}/clicklens"
ns=clicklens; cs=clickstack
pin() { awk -v key="$1" '/^clicklens:/{f=1; next} f && /^[^ #]/{f=0} f && $1==key":"{print $2; exit}' "${ROOT}/versions.yaml"; }
kc() { kubectl --context "${context}" "$@"; }
hm() { helm --kube-context "${context}" "$@"; }
rand() { head -c 48 /dev/urandom | base64 | tr -d '/+=' | head -c "${1:-32}"; }
[[ -f "${src}/charts/clicklens/Chart.yaml" ]] || { echo "run hack/build-clicklens.sh first" >&2; exit 1; }
[[ "$(kc get nodes -l clicklens.io/pool=clickhouse --no-headers | wc -l)" -ge 1 && "$(kc get nodes -l clicklens.io/pool=apps --no-headers | wc -l)" -ge 1 ]] ||
  { echo "label nodes clicklens.io/pool=apps and clicklens.io/pool=clickhouse" >&2; exit 1; }

log "namespaces, storage classes, pull secret"
for n in "${ns}" "${cs}"; do kc get namespace "${n}" >/dev/null 2>&1 || kc create namespace "${n}" >/dev/null; done
for c in clicklens-hot clicklens-semihot; do
  kc apply -f - >/dev/null <<EOT
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: ${c}}
provisioner: disk.csi.azure.com
parameters: {skuName: StandardSSD_LRS}
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
EOT
done
if [[ -n "${REGISTRY_SERVER:-}" ]]; then
  for n in "${ns}" "${cs}"; do CONTEXT="${context}" "${ROOT}/scripts/ensure-registry-secret.sh" "${n}" >/dev/null; done
  # The chart has no pull secrets: attach it to the default account, and adopt the ops account with it already in place.
  kc -n "${ns}" patch serviceaccount default -p '{"imagePullSecrets":[{"name":"dbaas-registry"}]}' >/dev/null
  kc -n "${ns}" apply -f - >/dev/null <<EOT
apiVersion: v1
kind: ServiceAccount
metadata:
  name: clicklens-ops
  labels: {app.kubernetes.io/managed-by: Helm}
  annotations: {meta.helm.sh/release-name: clicklens, meta.helm.sh/release-namespace: ${ns}}
imagePullSecrets: [{name: dbaas-registry}]
EOT
fi

log "operators"
hm repo add clickstack https://clickhouse.github.io/ClickStack-helm-charts >/dev/null 2>&1 || true
hm repo add strimzi https://strimzi.io/charts/ >/dev/null 2>&1 || true
hm repo update >/dev/null
hm upgrade --install clickstack-operators clickstack/clickstack-operators -n "${cs}" --wait --timeout 8m >/dev/null
hm upgrade --install strimzi strimzi/strimzi-kafka-operator --version "$(pin strimziChart)" -n "${ns}" --set "watchNamespaces={${ns}}" --wait --timeout 8m >/dev/null

log "secrets (generated once)"
secret() { # <namespace> <name> KEY=value...
  local n=$1 name=$2; shift 2
  kc -n "${n}" get secret "${name}" >/dev/null 2>&1 && return 0
  local a=(); for kv in "$@"; do a+=("--from-literal=${kv}"); done
  kc -n "${n}" create secret generic "${name}" "${a[@]}" >/dev/null
}
get() { kc -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d; }
tenants="$(python3 -c "import tomllib;print(' '.join(t['name'] for t in tomllib.load(open('${src}/config/tenants.toml','rb'))['tenant']))")"
secret "${ns}" clicklens-clickhouse "CH_PASSWORD=$(rand)" "CLICKHOUSE_PASSWORD=$(rand)"
secret "${cs}" clicklens-clickhouse-admin "password=$(get "${ns}" clicklens-clickhouse CH_PASSWORD)"
tok=(); pw=()
for t in ${tenants}; do T="$(echo "${t}" | tr 'a-z-' 'A-Z_')"; tok+=("CLICKLENS_TOKEN_${T}=$(rand 40)"); pw+=("CLICKLENS_CH_PASSWORD_${T}=$(rand)"); done
secret "${ns}" clicklens-tokens "${tok[@]}"
secret "${ns}" clicklens-logins "${pw[@]}"
existing() { kc -n "${cs}" get secret clickstack-secret -o jsonpath="{.data.$1}" 2>/dev/null | base64 -d || true; }
# HyperDX decodes this one to exactly 32 bytes: 64 hex characters.
rvhex() { local v; v="$(existing "$1")"; [[ ${#v} -eq 64 ]] && echo "${v}" || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rv() { local v; v="$(existing "$1")"; echo "${v:-$(rand 32)}"; }

# The ClickHouse pods run as this account (ClickLens's install.sh creates it with the Azure workload identity annotation,
# which this rehearsal does not use). Without it the operator's version probe can start no pod and waits for ever.
kc -n "${cs}" get serviceaccount clickhouse >/dev/null 2>&1 || kc -n "${cs}" create serviceaccount clickhouse >/dev/null

log "ClickStack (ClickHouse, Keeper, MongoDB, HyperDX)"
hm upgrade --install clickstack clickstack/clickstack --version "$(pin clickstackChart)" -n "${cs}" \
  -f "${src}/deploy/aks/clickstack-values.yaml" -f "${vals}/clickstack-values.yaml" \
  --set-string clickstack.secrets.CLICKHOUSE_PASSWORD="$(get "${ns}" clicklens-clickhouse CLICKHOUSE_PASSWORD)" \
  --set-string clickstack.secrets.CLICKHOUSE_APP_PASSWORD="$(rv CLICKHOUSE_APP_PASSWORD)" \
  --set-string clickstack.secrets.MONGODB_PASSWORD="$(rv MONGODB_PASSWORD)" \
  --set-string clickstack.secrets.HYPERDX_API_KEY="$(rv HYPERDX_API_KEY)" \
  --set-string clickstack.secrets.EXPRESS_SESSION_SECRET="$(rv EXPRESS_SESSION_SECRET)" \
  --set-string clickstack.secrets.TOKEN_ENCRYPTION_KEY="$(rvhex TOKEN_ENCRYPTION_KEY)" \
  --set-string clickstack.secrets.OTLP_AUTH_TOKEN="$(get "${ns}" clicklens-tokens CLICKLENS_TOKEN_DEFAULT)" \
  --timeout 10m
# Not waited for here: HyperDX sends its own telemetry to the ClickLens gateway (the next release) and its API exits while
# that does not exist yet, so the two are waited for together below.

log "ClickLens"
"${src}/charts/clicklens/sync-files.sh" --check || true
# Not --wait: the writers cannot start until the bootstrap hook has created the tables (their exporter checks the schema when
# it starts), and Helm runs a post-install hook only after the release is ready, so a waited install waits for itself. The
# hook runs as soon as the resources exist; the pods are waited for below.
hm upgrade --install clicklens "${src}/charts/clicklens" -n "${ns}" -f "${vals}/clicklens-values.yaml" --timeout 20m
log "waiting for the bootstrap, the writers and the gateway"
# Helm rewrites the adopted ServiceAccount from the chart, which drops the pull secret; put it back for the hook pods.
for _ in $(seq 1 60); do
  kc -n "${ns}" patch sa clicklens-ops -p '{"imagePullSecrets":[{"name":"dbaas-registry"}]}' >/dev/null 2>&1 && break
  sleep 2
done
for _ in $(seq 1 90); do
  kc -n "${ns}" get job clicklens-bootstrap >/dev/null 2>&1 && break
  [[ -n "$(kc -n "${ns}" get deploy clicklens-writer -o name 2>/dev/null)" ]] && sleep 5
  sleep 2
done
kc -n "${ns}" rollout status deploy/clicklens-writer --timeout=15m
kc -n "${ns}" rollout status deploy/clicklens-gateway --timeout=5m
kc -n "${cs}" rollout status deploy/clickstack-app --timeout=10m
log "ClickLens is up: kubectl -n ${ns} get pods; kubectl -n ${cs} get pods"
