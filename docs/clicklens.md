# ClickLens on the DBaaS cluster

Installed by `ENV=aks-rehearsal ./hack/clicklens-up.sh` from the commit pinned in `versions.yaml` (`clicklens:`).
Build the ops image first: `BASE_IMAGE=quay.io/fedora/python-312:latest hack/build-clicklens.sh --push <registry>`.

## Endpoints (ClusterIP only, no public address)

| What | Address |
|---|---|
| OTLP/HTTP | `http://clicklens-gateway.clicklens.svc.cluster.local:4318` (gRPC 4317, HEC 8088, remote-write 9201, syslog 5514, Fluent 24224) |
| Auth | `Authorization: Bearer <token>`; one token per tenant in secret `clicklens-tokens` (ns `clicklens`), e.g. `CLICKLENS_TOKEN_DEFAULT` |
| HyperDX UI and API | service `clickstack-app` in ns `clickstack`, ports 3000 and 8000 (`kubectl port-forward`) |

## Verified

A JSON log posted to `/v1/logs` with the `default` token returned HTTP 200 and appeared in `default.otel_logs_all` within seconds
(gateway, Kafka, writer, ClickHouse).

## Reduced profile (`environments/aks-rehearsal/clicklens/`)

One ClickHouse server, one Keeper, one MongoDB member, one Kafka broker, one gateway, one writer, no autoscaling, no cold readers,
no ingress, no SSO. Placement is by node labels `clicklens.io/pool` (`clickhouse` on the system node, `apps` on two database nodes).
This is a rehearsal size: a node loss loses ingestion until it returns.

## Known issues

- Sending data before the three Kafka topics exist makes the gateway retry; the first test record arrived late for that reason. In this
  run the topics were missing after a reinstall and were recreated from the Helm manifest.
- Kafka on `streamcell-aks` (eastus2, same 10.224.0.0/12 range, so no peering): private endpoint `clicklens-gateway-pe` there reaches the gateway through Private Link Service `clicklens-gateway-pls`. Collector manifest in `environments/aks-rehearsal/clicklens/streamcell/`. Deployed in `kc-aks00001` (the broker NetworkPolicies only admit that namespace), reading topic `tiered` as KafkaUser `clicklens-forwarder` over mutual TLS; it joined the group and holds all three partitions. The topic has had no new writes, so no Kafka record has been forwarded yet.
- Topic `tiered` on streamcell does not hold OTLP JSON: a sample of its messages is random upper-case text (a load-test payload), and the collector skips every message with a decode error. A backfill attempt stored nothing. Using it would need `encoding: text`/`raw` (one log line per message), or a different topic.
- Test producer (`streamcell/otlp-test-producer.yaml`): job `otlp-test-producer` writes OTLP JSON logs (4 services, info/warn/error) to topic `clicklens-otlp-test`; the collector reads it and 1,200 records from two runs landed in `otel_logs_all` (filter `ResourceAttributes['deployment.environment'] = 'streamcell-test'`). ClickLens stores severity lowercase. The cluster has no topic operator, so the topic was created with kafka-topics.sh, and its default-deny egress policy needed `allow-collector-to-clicklens`.
- Load job `streamcell/otlp-load.yaml` (4 pods x 40,000 messages, unpaced): all 160,000 records arrived in ClickHouse in about 90 s with no loss (about 1,800 records/s end to end) on the single-replica profile.
- Not yet wired: catalog `options.observe`, a ClickLens source for the catalog's database instances, ClickHouse inventory for the agent.

## Looking at the data

- HyperDX (search, dashboards): public service `hyperdx-public` (port 3000), restricted to one source IP. First visit: register an account.
- Grafana: public service `grafana-public` (port 80), same restriction, admin password in secret `dbaas-grafana-admin` (ns `monitoring`).
  Datasource `ClickLens (default tenant)` (plugin `grafana-clickhouse-datasource`, installed through `GF_INSTALL_PLUGINS` on the Grafana
  deployment, so a Helm upgrade of kube-prometheus-stack removes it unless the value is added there) connects as the tenant's ClickHouse user
  `clicklens_default`, from Secret `grafana-ds-clicklens`.
- Manifests: `environments/aks-rehearsal/clicklens/public-uis.yaml`.
- Grafana dashboard `Kafka via ClickLens` (folder ClickLens, uid `clicklens-kafka`): records by service and severity, errors over time, latest log lines,
  all for `deployment.environment = streamcell-test`. Source: `environments/aks-rehearsal/clicklens/grafana/kafka-clicklens.json`, loaded from ConfigMap
  `clicklens-dashboard-kafka` (label `grafana_dashboard=1`). The datasource alone shows nothing until a dashboard or Explore query uses it.
- Kafka broker metrics: collector `kafka-metrics` (streamcell/kafka-metrics.yaml) scrapes the Strimzi metrics port 9404 of the 3 brokers and 3
  controllers every 15 s and sends them as OTLP metrics to the gateway (tables `otel_metrics_gauge` / `otel_metrics_sum`, filter
  `ResourceAttributes['kafka.cluster'] = 'kc-aks00001'`). The cluster's `allowList` limits what exists: broker topic metrics, replica manager,
  controller, partition under-min-ISR and log size, plus JVM metrics. Dashboard row "Kafka brokers" shows rates, under-replicated partitions,
  offline replicas, ISR changes and log size per topic.
- Continuous load: Deployment `otlp-continuous` (3 pods, about 150 messages/s, about 170 records/s stored). Stop with
  `kubectl -n kc-aks00001 scale deploy/otlp-continuous --replicas=0`.
- Consumer lag: Deployment `kafka-lag` (streamcell/kafka-lag.yaml) runs `kafka-consumer-groups --describe` every 15 s for group `clicklens-forwarder` and posts
  `kafka_consumergroup_{current_offset,log_end_offset,lag}` as OTLP gauges. It only sees groups KafkaUser `clicklens-forwarder` may describe; to cover all groups,
  enable `kafkaExporter` in the Kafka resource (not done, it edits the customer cluster). A partition with no committed offset reports no lag.
