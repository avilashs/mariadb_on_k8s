# Basalt on the platform: ClickHouse as a service

[Basalt](https://github.com/avilashs/clickhouse_as_service) (ClickHouse as a service: API, Temporal workflows, cell agent,
Altinity operator, Envoy Gateway, placement policies) runs next to the databases on the same AKS cluster. A ClickHouse
instance is requested through the catalog (`engine: clickhouse`) or Basalt's own API.

## Install

```bash
hack/build-basalt.sh --push $REGISTRY_SERVER              # images from the commit pinned in versions.yaml
# an instance file for its state database: environments/<env>/instances/basalt-db.yaml (owner basalt, database basalt)
ENV=<env> CONTROL_NODES="<3 nodes in 3 zones>" RELAX_TAINT_NODES="<those that carry the database taint>" hack/basalt-up.sh
```
`hack/basalt-up.sh` installs the Altinity operator, Envoy Gateway and Basalt's policies from Basalt's own manifests, makes the
secrets once (database DSN, one token per project, the agent token), and installs `charts/basalt` (Temporal development
server on a volume, API and worker in one pod, the agent, the auditor). The catalog is told about it with `BASALT_URL`
and `BASALT_TOKENS` (`hack/dbaas-catalog-up.sh`).

## What had to be different on AKS (all found by running it)

| Finding | What was done |
|---|---|
| Basalt's agent hands out *free* nodes by relabelling them `dedicated` and swapping the taint. AKS refuses to change a label or taint that the **node pool** defines ("configured on node pool") | The free pool is created with **no** pool-level label or taint; the label `basalt.io/pool=free` and the taint are set on the node with kubectl |
| Every cluster gets **three Keeper pods**, one per node and one per zone, on nodes labelled `basalt.io/pool=control`, tolerating only Basalt's taint | Three nodes in three zones are labelled `control`. The two database nodes there carried `workload=database:NoSchedule`, so the taint was removed from those two **pools** through the Azure API (kubectl cannot remove a pool's taint). A rehearsal shortcut: on a real cluster give Basalt its own control pool |
| The shared tier needs gVisor, which AKS does not have | The cell is configured with no shared capacity; only the dedicated tier works (`dt-1`). Sizes other than `dt-1` and the shared ones are not defined in Basalt |
| Dedicated clusters take whole nodes | One extra node pool (one D4s_v5) fills the 20 vCPU quota; one dedicated cluster at a time |
| Temporal's development server needs `$USER` | Set in the chart; the pod runs as a numeric user with no passwd entry |
| Basalt's create call returns an **Operation**; the cluster id is its `clusterId` | The catalog's adapter read the operation id as the cluster id (it polled a cluster that did not exist, for ten minutes, before this was seen); fixed, and the test now answers like Basalt |
| `NetworkPolicy` | AKS enforces them with Cilium, so Basalt's kube-router stand-in is not installed |

## Verified on AKS

A dedicated cluster (`dt-1`, one shard, one replica, "no HA") created through Basalt's API: ACTIVE after about 24 minutes
the first time (most of it waiting on the node, then on the Keepers; see the findings above). The second run, through the
catalog, was ACTIVE within about 10 minutes of the request; the exact time was not recorded, because the catalog was
polling the operation id at that moment. ClickHouse 26.8.34.13 served queries over TLS; a replicated table took 100,000
rows and read them back; the volume is 5 GiB; deleting the cluster returned its node to the free pool in about two
minutes. Through the catalog: request, ACTIVE, connection details with the CA and the admin credentials, a working
login with them, and 404 for another project.

## Limits

- Dedicated tier only, one cluster at a time, "no HA" (one replica) in this quota. Replicas and shards need more free nodes.
- The endpoint host (`<id>.cell1.db.example.com`) resolves only if DNS points at the gateway; the gateway is a
  ClusterIP service here. Inside the cluster use the pod or service names, or port-forward.
- Temporal is the development server with a SQLite file: one node, no HA. A real deployment runs Temporal properly.
- Backups to Azure Blob are "implemented, not tested live" in Basalt and are not configured here.
- The tenant `admin` cannot create plain `MergeTree` tables or read `system.zookeeper`, by Basalt's design: use
  `ReplicatedMergeTree`.
- Basalt's tenant API is not exposed outside the cluster; the catalog is its front door here.
