#!/usr/bin/env bash
# Installs the on-call triage agent (charts/db-oncall-agent) for ENV, after the platform and the instances.
#
#   ENV=kind hack/oncall-agent-up.sh
#
# Creates, once and never overwritten, the Secrets the chart reads (nothing secret is in the repository):
#   state     the URL of the state database (the instance named in environments/$ENV/oncall-agent.yaml, default
#             triage-state; its owner role triage_state)
#   tokens    the SHA-256 hashes of the machine tokens (alertmanager = webhook, prometheus = metrics, viewer, oncall);
#             the webhook token itself is in monitoring/db-triage-agent-webhook-token (hack/platform-up.sh), the
#             others in db-triage-agent-client-tokens
#   feedback  the key that signs the rating links
#   ca        the CA certificates (public) of every database it connects to and of the state database
# and the db credentials Secret (scripts/ensure-oncall-agent-secrets.sh). Then syncs the release.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=hack/lib.sh
source "${ROOT}/hack/lib.sh"
: "${ENV:?set ENV}"
platform_file="${ROOT}/environments/${ENV}/platform.yaml"
context="$(yq -r '.kubeContext' "${platform_file}")"
instances_dir="${INSTANCES_DIR:-${ROOT}/environments/${ENV}/instances}"
overrides="${ROOT}/environments/${ENV}/oncall-agent.yaml"
state_instance="triage-state"
[[ -f "${overrides}" ]] && state_instance="$(yq -r '.stateInstance // "triage-state"' "${overrides}")"
ns="${ONCALL_AGENT_NAMESPACE:-ops-triage}"
kc() { kubectl --context "${context}" "$@"; }
exists() { kc -n "$1" get secret "$2" >/dev/null 2>&1; }
hash() { printf '%s' "$1" | sha256sum | awk '{print $1}'; }
new_token() { echo "tra_$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')"; }

"${ROOT}/scripts/ensure-oncall-agent-secrets.sh" "${context}" "${instances_dir}"
# A private registry (the AKS rehearsal): the agent's namespace needs the pull secret too.
if [[ -n "${REGISTRY_SERVER:-}" ]]; then
  CONTEXT="${context}" "${ROOT}/scripts/ensure-registry-secret.sh" "${ns}" >/dev/null
fi

# state database
if ! exists "${ns}" db-triage-agent-state; then
  [[ -n "$(kc -n "db-${state_instance}" get cluster "${state_instance}" -o name 2>/dev/null)" ]] ||
    { echo "the state database instance ${state_instance} does not exist: add environments/${ENV}/instances/${state_instance}.yaml" >&2; exit 1; }
  pw="$(kc -n "db-${state_instance}" get secret "${state_instance}-triage-state-credentials" -o jsonpath='{.data.password}' | base64 -d)"
  kc -n "${ns}" create secret generic db-triage-agent-state \
    --from-literal=url="postgresql://triage_state:${pw}@${state_instance}-rw.db-${state_instance}.svc:5432/triage_state" >/dev/null
  log "created ${ns}/db-triage-agent-state"
fi

# machine tokens: only hashes go to the agent
if ! exists "${ns}" db-triage-agent-tokens; then
  exists monitoring db-triage-agent-webhook-token ||
    { echo "monitoring/db-triage-agent-webhook-token is missing: run hack/platform-up.sh with oncallAgent.enabled first" >&2; exit 1; }
  webhook="$(kc -n monitoring get secret db-triage-agent-webhook-token -o jsonpath='{.data.token}' | base64 -d)"
  metrics="$(new_token)"; viewer="$(new_token)"; oncall="$(new_token)"
  kc -n "${ns}" create secret generic db-triage-agent-client-tokens \
    --from-literal=metrics="${metrics}" --from-literal=viewer="${viewer}" --from-literal=oncall="${oncall}" >/dev/null
  kc -n "${ns}" create secret generic db-triage-agent-tokens --from-literal=tokens.yaml="tokens:
  - {name: alertmanager, sha256: $(hash "${webhook}"), roles: [webhook]}
  - {name: prometheus, sha256: $(hash "${metrics}"), roles: [metrics]}
  - {name: viewer, sha256: $(hash "${viewer}"), roles: [viewer]}
  - {name: oncall, sha256: $(hash "${oncall}"), roles: [oncall]}
" >/dev/null
  log "created ${ns}/db-triage-agent-tokens"
fi

exists "${ns}" db-triage-agent-feedback ||
  kc -n "${ns}" create secret generic db-triage-agent-feedback --from-literal=secret="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40)" >/dev/null

# The CA certificates are public. The bundle is rebuilt on every run, so a new instance's CA is picked up.
bundle="$(mktemp)"
trap 'rm -f "${bundle}"' EXIT
add_ca() { # <namespace> <secret>
  kc -n "$1" get secret "$2" -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d >>"${bundle}" && echo >>"${bundle}" || true
}
for file in "${instances_dir}"/*.yaml; do
  [[ -e "${file}" ]] || continue
  name="$(yq -r '.name' "${file}")"
  if [[ "$(yq -r '.oncallAgent.enabled // false' "${file}")" == "true" || "${name}" == "${state_instance}" ]]; then
    if [[ "$(yq -r '.engine' "${file}")" == "mariadb" ]]; then add_ca "db-${name}" "${name}-ca-bundle"; else add_ca "db-${name}" "${name}-ca"; fi
  fi
done
[[ -s "${bundle}" ]] || { echo "no CA certificate found" >&2; exit 1; }
kc -n "${ns}" create secret generic db-triage-agent-ca --from-file=ca-bundle.pem="${bundle}" --dry-run=client -o yaml | kc apply -f - >/dev/null

log "syncing the agent for ENV=${ENV}"
(cd "${ROOT}" && ENV="${ENV}" helmfile -f helmfile.d/20-oncall-agent.yaml.gotmpl sync --skip-deps)
log "agent for ENV=${ENV} is in place: kubectl -n ${ns} get pods"
