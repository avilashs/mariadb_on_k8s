# The DBaaS catalog

`tools/dbaas-catalog`, deployed by `charts/dbaas-catalog` (`hack/dbaas-catalog-up.sh`). A project asks for an instance and
gets an endpoint and credentials.

```bash
curl -X POST $CATALOG/v1/projects/demo/instances -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' -d '{
  "name": "shop", "engine": "mariadb", "size": "small", "replicas": 1,
  "databases": [{"name": "shop", "owner": "shop_owner"}],
  "options": {"diagnose": true, "optimizer": true}}'
curl $CATALOG/v1/projects/demo/instances/shop                         # state: PROVISIONING, ACTIVE, FAILED, DELETING
curl $CATALOG/v1/projects/demo/instances/shop/connection              # host, port, TLS, CA, users, where each password is
curl "$CATALOG/v1/projects/demo/instances/shop/connection?reveal=true" # with the passwords
curl -X DELETE $CATALOG/v1/projects/demo/instances/shop
```

| Request field | Meaning |
|---|---|
| `engine` | `mariadb`, `postgres`, `clickhouse` |
| `size` | `small`, `medium`, `large` (MariaDB, PostgreSQL); ClickHouse takes Basalt's own size names |
| `replicas` | 1 to 4 read replicas (default 2) |
| `databases` | databases and their owner roles (default `app` and `app_owner`); `dbaas_canary` and `canary` are reserved |
| `options.diagnose` | the on-call triage agent reads the instance and triages its critical alerts |
| `options.optimizer` | the AI query optimizer, notify-only, on the first database (not for ClickHouse) |
| `options.observe` | ClickLens; refused until ClickLens is installed (`observe: true` in the chart) |

How it behaves:
- **Projects.** One token per project. A token reaches only its project, and an instance of another project answers
  404, not 403. Instance names are unique across projects, because the instance's namespace is `db-<name>`.
- **MariaDB and PostgreSQL.** The catalog writes the instance file into the ConfigMap `instfile-<name>` and starts a Job
  running `hack/dbaas-apply.sh apply <name>` in the installer image (the platform's charts and scripts). The state comes
  from the Job and from the operator's own status (the MariaDB `Ready` condition, the CloudNativePG cluster phase and
  ready instances). A failed Job shows as FAILED with the Job's name. Delete removes the instance file first, so a later
  apply cannot bring the instance back, then runs the removal Job, then drops the record.
- **ClickHouse.** `BASALT_URL` and one Basalt token per project (`BASALT_TOKENS`). The request, the state and the
  connection are mapped to Basalt's cluster API (tested against a fake Basalt, not a real one).
- **Credentials.** The connection call returns the Secret that holds each password, not the password; `reveal=true`
  returns it. Treat a project token as able to read its instances' passwords.
- **Records.** One ConfigMap per instance in the catalog's namespace. No database of its own. One replica of the service.

Limits: no resize, upgrade, backup or restore calls, no quotas, no usage metering, no public endpoint for MariaDB and
PostgreSQL (the connection host is a cluster-internal name), and the installer runs with cluster-admin rights in its
own account (the API pod has none). Treat it as the first version of the request path.
