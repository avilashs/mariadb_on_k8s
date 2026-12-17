# The database service, end to end

One catalog in front, three engines behind it, three add-ons around every instance.

```
project token ──► dbaas-catalog (API, records in ConfigMaps) ──┬─► MariaDB, PostgreSQL: installer Job (the platform's own charts and scripts)
                                                                └─► ClickHouse: Basalt's API (avilashs/clickhouse_as_service)
add-ons, chosen per instance:   diagnose ► on-call triage agent    optimizer ► AI query optimizer    observe ► ClickLens
```

| # | Piece | Status |
|---|---|---|
| 1 | MariaDB on Kubernetes (and PostgreSQL) | Built and tested: operators, drain-guard, backups and point in time recovery, alerts, canary, node rotation and upgrades, load and stress tests. Docs: `operations.md`, `aks-rehearsal-report.md`, `stress-test-report.md` |
| 2 | On-call triage agent | Integrated, opt-in per instance (`options.diagnose`). 8 of 8 end-to-end checks on AKS, a real model diagnosing a stopped replica. `oncall-agent.md` |
| 3 | AI query optimizer | Integrated, opt-in per instance (`options.optimizer`), notify-only. MariaDB and PostgreSQL. `query-optimizer.md` |
| 4 | ClickLens (observability on ClickHouse) | **Not installed.** Design read, sizing compared with this cluster (below). `options.observe` is refused until it is |
| 5 | ClickHouse | **Not installed.** The catalog's adapter for Basalt is written and tested against a fake; Basalt itself is not deployed on AKS. A ClickHouse request is refused with a clear error until `BASALT_URL` is set |
| 6 | The catalog (this document) | Built and verified on AKS with MariaDB. `dbaas-catalog.md` |

## What the catalog is, and is not

It is the request path: create, describe, list, connect, delete, with a token per project and one record per instance.
It is not a control plane that runs databases: that stays with the operators, and the instance files remain the source
of truth for what the platform runs (an instance made through the catalog is an instance file in a ConfigMap, applied
by the same `hack/instances-up.sh`). It has no resize, no upgrade, no backup or restore calls yet, no quotas, no billing.

## What is missing for pieces 4 and 5

**ClickHouse through Basalt.** Basalt's control plane (Postgres, Temporal, API, worker) runs on the host in its own
development setup, its cell expects pool taints (`basalt.io/pool`), a gVisor shared tier (AKS has no gVisor) and
placement admission policies, and its dedicated tier takes whole nodes. Deploying it here means: the control plane as
Deployments (Postgres from a platform instance, Temporal), the operator and gateway, node pools labelled for the
dedicated tier, and Azure Blob for its backups (marked "not yet tested live" in its README). Only the dedicated tier is
possible on AKS. Each ClickHouse cluster then needs its own nodes: within the subscription's 20 vCPU quota that is one
small cluster next to the current platform.

**ClickLens.** Its AKS install assumes its own Terraform-built cluster (system, apps and one ClickHouse pool per zone),
ClickHouse nodes of 8 vCPU and 64 GiB, three Kafka brokers, three writers of 2 vCPU, and cold storage on Blob with
workload identity. The reduced profile (one ClickHouse, one Kafka broker, one writer, one gateway) fits the current
cluster by request counts, but needs the ClickStack operators, an `ops` image built from a Python base (the sandbox
cannot pull Docker Hub images or build with ACR tasks), a storage account for the cold tier, and Entra ID for sign in
(or its rehearsal profile without SSO). It has never been applied to Azure by its author either.

Neither is small. They are the next two pieces of work, in this order: Basalt (it provides the ClickHouse engine and the
catalog's third engine), then ClickLens (which can use Basalt's ClickHouse as its backend, or its own).
