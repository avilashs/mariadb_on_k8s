#!/usr/bin/env bash
# The on-call triage agent (charts/db-oncall-agent) against real instances, with real faults. Needs the platform, the
# instances `alpha` (MariaDB, 2 replicas) and `ledger` (PostgreSQL) with oncallAgent.enabled, and the agent
# (hack/oncall-agent-up.sh). The model provider does not matter here: the fixed diagnostic bundle and the validated
# report are what is checked.
#
#  - the service is up on both replicas and reaches its state database; calls need a token, and a viewer token cannot
#    post alerts
#  - the agent's accounts are read-only: no write and no data, on MariaDB and on PostgreSQL
#  - a stopped replica on MariaDB: the alert goes through the real Alertmanager route, and the report names the broken
#    replication and cites what the agent read from the replica
#  - a blocked write on PostgreSQL: a report is posted for the PostgreSQL instance
#  - the kill switch stops triage for a cluster and releases it
#
# Alerts for one cluster within 15 minutes are grouped into one incident (by design), so a second run inside that window
# finds no new report: wait 15 minutes between runs.
set -euo pipefail
# shellcheck source=tests/e2e/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NS="${ONCALL_AGENT_NAMESPACE:-ops-triage}"
WORK="$(mktemp -d)"
PF=()
cleanup() {
  local pid p
  for pid in "${PF[@]:-}"; do [[ -n "${pid}" ]] && kill "${pid}" 2>/dev/null || true; done
  # leave the instances as they were
  for p in $(replicas); do
    sql alpha "${p}" -e "START SLAVE" >/dev/null 2>&1 || true
  done
  rm -rf "${WORK}"
}
trap cleanup EXIT

secret_value() { kc -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d; }
replicas() { kc -n db-alpha get pods -l 'app.kubernetes.io/name=mariadb,k8s.mariadb.com/role=replica' -o jsonpath='{.items[*].metadata.name}'; }

# Port-forward to the service (a replica); retry until it answers.
kc -n "${NS}" port-forward svc/db-triage-agent 18080:80 >/dev/null 2>&1 &
PF+=($!)
for _ in $(seq 1 30); do curl -fsS -m 3 http://127.0.0.1:18080/healthz >/dev/null 2>&1 && break; sleep 1; done

VIEWER="$(secret_value "${NS}" db-triage-agent-client-tokens viewer)"
ONCALL="$(secret_value "${NS}" db-triage-agent-client-tokens oncall)"
WEBHOOK="$(secret_value monitoring db-triage-agent-webhook-token token)"
api() { local tok="$1" method="$2" path="$3"; shift 3; curl -sS -m 20 -X "${method}" -H "Authorization: Bearer ${tok}" -H 'content-type: application/json' "$@" "http://127.0.0.1:18080${path}"; }
code() { local tok="$1" method="$2" path="$3"; shift 3; curl -sS -m 20 -o /dev/null -w '%{http_code}' -X "${method}" -H "Authorization: Bearer ${tok}" -H 'content-type: application/json' "$@" "http://127.0.0.1:18080${path}"; }

alert_json() { # alertname namespace severity
  jq -nc --arg a "$1" --arg ns "$2" --arg sev "$3" \
    '{alerts:[{status:"firing",labels:{alertname:$a,namespace:$ns,severity:$sev,instance:"e2e"},annotations:{summary:"e2e fault"},startsAt:(now|todate)}]}'
}

# report_for <cluster> <since-epoch>: the newest report of the cluster created after the time, as JSON; waits up to 4 minutes.
report_for() {
  local cluster="$1" since="$2" deadline=$((SECONDS + 240)) r
  while ((SECONDS < deadline)); do
    r="$(api "${VIEWER}" GET /reports | jq -c --arg c "${cluster}" --argjson t "${since}" '[.[] | select(.cluster == $c and (.created_at | sub("\\.[0-9]+";"") | sub("\\+00:00$";"Z") | fromdateiso8601) >= $t)] | first // empty')"
    [[ -n "${r}" ]] && { echo "${r}"; return 0; }
    sleep 5
  done
  return 1
}

check_up() {
  local ready
  ready="$(kc -n "${NS}" get deploy db-triage-agent -o jsonpath='{.status.readyReplicas}')"
  [[ "${ready}" == "$(kc -n "${NS}" get deploy db-triage-agent -o jsonpath='{.spec.replicas}')" ]] || { echo "ready replicas: ${ready:-0}"; return 1; }
  [[ "$(code "${VIEWER}" GET /readyz)" == 200 ]] || { echo "/readyz is not 200: the state database is not reachable"; return 1; }
}
check_auth() {
  [[ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/reports)" == 401 ]] || { echo "an unauthenticated call was not refused"; return 1; }
  [[ "$(code "${VIEWER}" POST /webhook/alertmanager -d "$(alert_json X db-alpha critical)")" == 403 ]] || { echo "a viewer token could post an alert"; return 1; }
  [[ "$(code "${VIEWER}" POST /kill-switch -d '{"engaged":true}')" == 403 ]] || { echo "a viewer token could pull the kill switch"; return 1; }
}
# Output is captured before it is searched: under pipefail, grep -q closing the pipe early fails the pipeline.
refused() { local out; out="$("$@" 2>&1 || true)"; grep -qiE "denied|permission|read-only|ssl|secure transport" <<<"${out}"; }
check_mariadb_account() {
  local pw primary grants
  pw="$(secret_value "${NS}" db-triage-agent-db-credentials TRIAGE_MYSQL_PASSWORD)"
  primary="$(primary_pod alpha)"
  my() { kc -n db-alpha exec "${primary}" -c mariadb -- mariadb "$@" -utriage_agent -p"${pw}"; }
  grants="$(my --ssl -N -e "SHOW GRANTS" 2>&1)"
  grep -qE "REPLICA MONITOR|SLAVE MONITOR" <<<"${grants}" || { echo "the account lacks REPLICA MONITOR: ${grants}"; return 1; }
  refused my --ssl -e "CREATE DATABASE agent_must_not_write" || { echo "the account could create a database"; return 1; }
  refused my --ssl -e "SELECT 1 FROM orders.nonexistent LIMIT 1" || { echo "the account can read the data schema"; return 1; }
  refused my --ssl-mode=DISABLED -e "SELECT 1" || { echo "the account connected without TLS"; return 1; }
}
check_pg_account() {
  local pw primary member
  pw="$(secret_value "${NS}" db-triage-agent-db-credentials TRIAGE_PG_PASSWORD)"
  primary="$(kc -n db-ledger get cluster ledger -o jsonpath='{.status.currentPrimary}')"
  pg() { kc -n db-ledger exec "${primary}" -c postgres -- env PGPASSWORD="${pw}" psql -h 127.0.0.1 -U triage_agent -d ledger -Atc "$1"; }
  member="$(pg 'select pg_has_role(current_user, $$pg_monitor$$, $$member$$)' 2>&1)"
  [[ "${member}" == t ]] || { echo "the role is not a pg_monitor member: ${member}"; return 1; }
  refused pg 'create table agent_must_not_write(i int)' || { echo "the role could create a table"; return 1; }
  local priv
  priv="$(pg 'select has_database_privilege(current_user, $$ledger$$, $$create$$)' 2>&1)"
  [[ "${priv}" == f ]] || { echo "the role may create objects in ledger: ${priv}"; return 1; }
}

# ------------------------------------------------------------------ a stopped replica on MariaDB, through Alertmanager
fault_replication_report() {
  local replica started am report cat tools
  replica="$(replicas | awk '{print $1}')"
  [[ -n "${replica}" ]] || { echo "alpha has no replica"; return 1; }
  sql alpha "${replica}" -e "STOP SLAVE" >/dev/null
  started="$(date +%s)"
  # The real route: Alertmanager's API -> the receiver -> the agent's webhook with its token.
  am="$(kc -n monitoring get pods -l app.kubernetes.io/name=alertmanager -o jsonpath='{.items[0].metadata.name}')"
  kc -n monitoring exec "${am}" -c alertmanager -- wget -qO- --post-data "$(jq -nc '[{labels:{alertname:"MariaDBReplicationStopped",namespace:"db-alpha",severity:"critical",instance:"e2e"},annotations:{summary:"e2e: replication stopped"}}]')" \
    --header 'Content-Type: application/json' http://127.0.0.1:9093/api/v2/alerts >/dev/null
  report="$(report_for alpha "${started}")" || { echo "no report for alpha within 4 minutes of the alert"; api "${VIEWER}" GET /jobs | head -c 600; return 1; }
  echo "${report}" >"${WORK}/alpha-report.json"
  cat="$(jq -r '.hypothesis' <<<"${report}")"
  [[ "${cat}" == replication_broken ]] || { echo "hypothesis is '${cat}', not replication_broken"; jq -c . <<<"${report}"; return 1; }
  # the report must show what was read from the replica
  api "${VIEWER}" GET "/reports/$(jq -r '.report_id' <<<"${report}")" >"${WORK}/alpha-report.md"
  grep -qi "mysql_replication" "${WORK}/alpha-report.md" || { echo "the report does not cite mysql_replication"; head -40 "${WORK}/alpha-report.md"; return 1; }
  tools="$(api "${VIEWER}" GET "/triage/$(jq -r '.triage_id' <<<"${report}")/trace" | jq -r '[.. | objects | select(has("tool")) | .tool] | unique | join(",")' 2>/dev/null || true)"
  [[ "${tools}" == *mysql_replication* ]] || { echo "the trace has no mysql_replication call (tools: ${tools})"; return 1; }
}
check_replication_healed() {
  local replica deadline
  replica="$(replicas | awk '{print $1}')"
  sql alpha "${replica}" -e "START SLAVE" >/dev/null
  deadline=$((SECONDS + 120))
  until [[ "$(replica_status alpha "${replica}")" == "Yes Yes" ]]; do
    ((SECONDS < deadline)) || { echo "replication did not resume: $(replica_status alpha "${replica}")"; return 1; }
    sleep 3
  done
}

# ------------------------------------------------------------------ a PostgreSQL alert
fault_pg_report() {
  local started r
  started="$(date +%s)"
  api "${WEBHOOK}" POST /webhook/alertmanager -d "$(alert_json DbWriteUnavailable db-ledger critical)" >/dev/null
  r="$(report_for ledger "${started}")" || { echo "no report for ledger within 4 minutes"; return 1; }
  [[ "$(jq -r '.alert' <<<"${r}")" == DbWriteUnavailable ]] || { echo "unexpected alert in the report: $(jq -r '.alert' <<<"${r}")"; return 1; }
  [[ -n "$(jq -r '.hypothesis // empty' <<<"${r}")" ]] || { echo "the report has no hypothesis"; return 1; }
}

check_kill_switch() {
  local started n
  [[ "$(code "${ONCALL}" POST /kill-switch -d '{"engaged":true,"cluster":"alpha"}')" == 200 ]] || { echo "the on-call token could not pull the kill switch"; return 1; }
  started="$(date +%s)"
  api "${WEBHOOK}" POST /webhook/alertmanager -d "$(alert_json MariaDBConnectionsHigh db-alpha critical)" >/dev/null
  sleep 25
  n="$(api "${VIEWER}" GET /reports | jq -c --argjson t "${started}" '[.[] | select(.cluster == "alpha" and .alert == "MariaDBConnectionsHigh" and (.created_at | sub("\\.[0-9]+";"") | sub("\\+00:00$";"Z") | fromdateiso8601) >= $t)] | length')"
  api "${ONCALL}" POST /kill-switch -d '{"engaged":false,"cluster":"alpha"}' >/dev/null
  [[ "${n}" == 0 ]] || { echo "a triage ran for alpha with its kill switch engaged"; return 1; }
}

check "the agent runs on every replica and reaches its state database" check_up
check "calls need a token; a viewer token can neither post alerts nor pull the kill switch" check_auth
check "MariaDB account: monitoring privileges, TLS, no write, no data" check_mariadb_account
check "PostgreSQL role: pg_monitor, no write, no application data" check_pg_account
check "a stopped MariaDB replica, alerted through Alertmanager, gets a report naming replication_broken with its evidence" fault_replication_report
check "the stopped replica resumes (the fault is removed)" check_replication_healed
check "a PostgreSQL alert gets a report for the PostgreSQL instance" fault_pg_report
check "the kill switch stops triage for one cluster and releases it" check_kill_switch
summary
