#!/usr/bin/env bash
# Run by the DBaaS catalog's Jobs (charts/dbaas-catalog): installs or removes one MariaDB or PostgreSQL instance with the
# platform's own scripts, so an instance made through the catalog is the same as one made from an instance file.
#
#   hack/dbaas-apply.sh apply <name>     the instance file is the ConfigMap instfile-<name> of the catalog's namespace
#   hack/dbaas-apply.sh delete <name>
#
# Inputs (environment): ENV (environments/<env>), CATALOG_NAMESPACE, CANARY_IMAGE, IN_CLUSTER=true when run in a Pod
# (a kubeconfig is then made from the service account, with the context name the platform file expects).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="${ROOT}/.bin:${PATH}"
action="${1:?apply|delete}" name="${2:?instance name}"
: "${ENV:?set ENV}"
ns="${CATALOG_NAMESPACE:-dbaas-catalog}"
platform_file="${ROOT}/environments/${ENV}/platform.yaml"
context="$(yq -r '.kubeContext' "${platform_file}")"

if [[ "${IN_CLUSTER:-}" == "true" ]]; then
  sa=/var/run/secrets/kubernetes.io/serviceaccount
  mkdir -p "${HOME:-/tmp}/.kube"
  export KUBECONFIG="${HOME:-/tmp}/.kube/config"
  kubectl config set-cluster in-cluster --server="https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}" --certificate-authority="${sa}/ca.crt" >/dev/null
  kubectl config set-credentials in-cluster --token="$(cat "${sa}/token")" >/dev/null
  kubectl config set-context "${context}" --cluster=in-cluster --user=in-cluster >/dev/null
fi
kc() { kubectl --context "${context}" "$@"; }
log() { printf '==> %s\n' "$*"; }

# Every instance file of the catalog, for the agent's inventory (it must list all of them, not only this one).
all_files() { # <dir>
  local d="$1" cm
  rm -rf "${d}" && mkdir -p "${d}"
  cp "${ROOT}/environments/${ENV}/instances/"*.yaml "${d}/" 2>/dev/null || true
  for cm in $(kc -n "${ns}" get configmap -l dbaas.local/catalog-instance-file=true -o name); do
    kc -n "${ns}" get "${cm}" -o json | yq -p json -r '.data | to_entries | .[] | .key' | while read -r key; do
      kc -n "${ns}" get "${cm}" -o jsonpath="{.data.${key//./\\.}}" >"${d}/${key}"
    done
  done
}

refresh_agent() {
  # The on-call agent's inventory follows the instance files; skip it where the agent is not installed.
  if ! kc get namespace ops-triage >/dev/null 2>&1 || ! kc -n ops-triage get deployment db-triage-agent >/dev/null 2>&1; then
    return 0
  fi
  all_files /tmp/all-instances
  log "refreshing the on-call agent's inventory"
  ENV="${ENV}" INSTANCES_DIR=/tmp/all-instances ONCALL_AGENT_IMAGE="$(kc -n ops-triage get deployment db-triage-agent -o jsonpath='{.spec.template.spec.containers[0].image}')" \
    "${ROOT}/hack/oncall-agent-up.sh"
}

case "${action}" in
  apply)
    one="$(mktemp -d)"
    kc -n "${ns}" get configmap "instfile-${name}" -o jsonpath="{.data.${name}\.yaml}" >"${one}/${name}.yaml"
    [[ -s "${one}/${name}.yaml" ]] || { echo "instance file instfile-${name} is empty or missing" >&2; exit 1; }
    # A private registry: the namespace the instance creates needs the pull secret, which exists once the namespace does.
    (
      for _ in $(seq 1 240); do
        if kc get namespace "db-${name}" >/dev/null 2>&1; then
          if kc -n "${ns}" get secret dbaas-registry >/dev/null 2>&1; then
            kc -n "${ns}" get secret dbaas-registry -o yaml | yq 'del(.metadata.namespace, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.ownerReferences)' |
              kc -n "db-${name}" apply -f - >/dev/null
          fi
          break
        fi
        sleep 2
      done
    ) &
    log "installing ${name}"
    ENV="${ENV}" INSTANCES_DIR="${one}" "${ROOT}/hack/instances-up.sh"
    wait
    if [[ "$(yq -r '.oncallAgent.enabled // false' "${one}/${name}.yaml")" == "true" ]]; then refresh_agent; fi
    ;;
  delete)
    empty="$(mktemp -d)"
    log "removing ${name}"
    ENV="${ENV}" INSTANCES_DIR="${empty}" "${ROOT}/scripts/instance-remove.sh" "${name}" || true
    kc -n "db-${name}" delete cluster.postgresql.cnpg.io "${name}" --ignore-not-found --wait=true --timeout=600s || true
    for rel in "${name}-qopt" "${name}-canary" "${name}-grants" "${name}-users" "${name}"; do
      helm --kube-context "${context}" -n "db-${name}" uninstall "${rel}" >/dev/null 2>&1 || true
    done
    helm --kube-context "${context}" -n default uninstall "ns-${name}" >/dev/null 2>&1 || true
    kc delete namespace "db-${name}" --ignore-not-found --wait=true --timeout=600s || true
    refresh_agent
    ;;
  *) echo "usage: $0 apply|delete <name>" >&2; exit 2 ;;
esac
log "${action} ${name}: done"
