# On-call triage agent

An optional add-on: a read-only agent ([avilashs/db_oncall_agent](https://github.com/avilashs/db_oncall_agent)) that
receives the platform's critical database alerts, reads the database, the pods and the metrics, and posts a hypothesis
with the evidence it read and the next checks for a human. It has no write path: it never restarts, kills, skips or
changes anything. Humans act.

## What runs

| Part | Where |
|---|---|
| The agent, 2 replicas, PodDisruptionBudget, default-deny network policy | namespace `ops-triage`, chart `charts/db-oncall-agent` |
| Its state database (audit trail, kill switch, incidents, job queue) | an instance of its own, `triage-state` (PostgreSQL), never one of the databases it diagnoses |
| Its database accounts | MariaDB `triage_agent`: `REPLICA MONITOR`, `PROCESS`, `SELECT` on `performance_schema`, TLS required, 4 connections, no data. PostgreSQL `triage_agent`: `pg_monitor` only |
| Its Kubernetes access | read pods, pod logs and events in the diagnosed namespaces. No exec, no Secrets, no writes |
| The route to it | Alertmanager sends alerts named `MariaDB*`, `Db*`, `DrainGuard*` with `severity=critical` to its webhook (`continue: true`: on-call is paged as before) with a machine token |
| The model | `scripted` (offline stand-in, no Azure) or `foundry-openai` / `foundry-claude` (a model deployed in an Azure AI Foundry resource) |

The agent maps an alert to a database by the alert's `namespace` label (an inventory entry per instance), and picks
the MariaDB tools or the PostgreSQL tools from the instance's engine. For MariaDB it asks every server (the primary's
service and each pod), because the primary shows nothing about a stopped replica. Runbooks for this platform's alert
names are in the agent repository (`runbooks/mysql/mariadb_platform.yaml`, `runbooks/postgresql/platform.yaml`).

## Turn it on

1. `environments/<env>/platform.yaml`: `oncallAgent: {enabled: true}` (Alertmanager route and token).
2. Each instance to diagnose: `oncallAgent: {enabled: true}` and, for MariaDB, `access.allowedNamespaces: [ops-triage]`.
3. A state database instance, `environments/<env>/instances/triage-state.yaml` (owner `triage_state`, database `triage_state`).
4. `environments/<env>/oncall-agent.yaml`: `stateInstance`, `provider`, and for a model the `foundry` block.
5. `make platform-up instances-up oncall-agent-up ENV=<env>`. `make oncall-agent-image` builds the image from the commit
   pinned in `versions.yaml` (`oncallAgent:`); build, load or push it as for the other images.

Secrets (state URL, token hashes, feedback key, database passwords, CA bundle) are created once by the scripts and
never committed. The viewer, on-call and metrics tokens are in `ops-triage/db-triage-agent-client-tokens`.

## A model

```bash
# an AI Services resource and a deployment, then the key into the cluster secret (never into the repository)
# values (not committed): ONCALL_AGENT_EXTRA_VALUES=file.yaml with
#   provider: foundry-openai
#   foundry: {openaiEndpoint: https://<resource>.openai.azure.com/, openaiDeployment: gpt-4.1}
kubectl -n ops-triage patch secret db-triage-agent-db-credentials -p '{"stringData":{"AZURE_OPENAI_API_KEY":"..."}}'
ONCALL_AGENT_EXTRA_VALUES=file.yaml make oncall-agent-up ENV=<env>
```

## What was verified (AKS rehearsal 3, Sweden Central)

`tests/e2e/oncall-agent.sh`: 8 of 8. The service runs on both replicas and reaches its state database; calls need a
token and a viewer token can neither post alerts nor pull the kill switch; the MariaDB account has the monitoring
privileges, refuses to create a database, refuses to read a data schema and refuses a connection without TLS; the
PostgreSQL role is a `pg_monitor` member and cannot create a table; a stopped MariaDB replica, alerted through the real
Alertmanager, gets a report naming `replication_broken` with `mysql_replication` as its evidence; a PostgreSQL alert
gets a report; the kill switch stops triage for one cluster and releases it.

With `gpt-4.1` (Foundry, Sweden Central): a stopped replica SQL thread on `alpha` was diagnosed `replication_broken`
with high confidence, naming `alpha-1`, ruling out lock waits, connections, node faults, certificates and crash loops,
every claim citing a tool call. One triage: 15 tool calls, 10 model turns, about 64,000 tokens, 60 seconds.

## Limits and decisions

- The agent diagnoses; it does not act. The report's next checks are for a human.
- The tests used the model on a handful of staged faults, not a graded set. Treat the reports as hypotheses, run it in
  shadow mode first (the agent has the grading tooling) and compare with what on-call finds.
- Only critical alerts are routed. Warnings are not triaged.
- Alerts for one cluster inside 15 minutes are grouped into one incident (alert storms make one triage).
- The network policy lets the agent reach the Kubernetes API on 443/6443 at any address (the API server's address
  differs per cluster), which also lets it reach the model endpoint. Tighten it with the API server's address and the
  model's private endpoint in staging.
- The image from the sandbox build is large (a Fedora Python base, about 1.9 GB): Docker Hub was rate limiting the
  build host. Build from `python:3.12-slim` (the default) where Docker Hub is reachable.
- A model costs money: this run was about 64,000 tokens per triage. Set a daily cap (the agent has one) before
  production.
