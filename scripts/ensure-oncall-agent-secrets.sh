#!/usr/bin/env bash
# The credentials of the on-call triage agent's database accounts (charts/db-oncall-agent).
#
#   scripts/ensure-oncall-agent-secrets.sh <context> <instances-dir>
#
# The agent has one MariaDB password and one PostgreSQL password for every database it diagnoses, so one value is
# generated once and kept in the agent's namespace; the account Secret of each opted-in instance
# (oncallAgent.enabled) carries the same value. Every Secret is created once and never overwritten. Run it after the
# instance namespaces exist and before the users and roles are applied.
set -euo pipefail
context="$1" dir="$2"
ns="${ONCALL_AGENT_NAMESPACE:-ops-triage}"
secret="db-triage-agent-db-credentials"
kc() { kubectl --context "${context}" "$@"; }

kc get namespace "${ns}" >/dev/null 2>&1 || kc create namespace "${ns}" >/dev/null
if ! kc -n "${ns}" get secret "${secret}" >/dev/null 2>&1; then
  pw="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)"
  kc -n "${ns}" create secret generic "${secret}" \
    --from-literal=TRIAGE_MYSQL_PASSWORD="${pw}" --from-literal=TRIAGE_PG_PASSWORD="${pw}" >/dev/null
  echo "created ${ns}/${secret}"
fi
pw="$(kc -n "${ns}" get secret "${secret}" -o jsonpath='{.data.TRIAGE_MYSQL_PASSWORD}' | base64 -d)"

for file in "${dir}"/*.yaml; do
  [[ -e "${file}" ]] || continue
  [[ "$(yq -r '.oncallAgent.enabled // false' "${file}")" == "true" ]] || continue
  name="$(yq -r '.name' "${file}")"
  target="${name}-triage-agent-credentials"
  kc -n "db-${name}" get secret "${target}" >/dev/null 2>&1 && continue
  if [[ "$(yq -r '.engine' "${file}")" == "postgres" ]]; then
    kc -n "db-${name}" create secret generic "${target}" --type=kubernetes.io/basic-auth \
      --from-literal=username=triage_agent --from-literal=password="${pw}" >/dev/null
  else
    kc -n "db-${name}" create secret generic "${target}" --from-literal=password="${pw}" >/dev/null
  fi
  echo "created db-${name}/${target}"
done
