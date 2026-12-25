# Building the data layer on Strata

This is a guide for building a small change-data-capture (CDC) pipeline
yourself, on top of the platform. It explains what each part does, why it is
there and how it uses what the platform already gives you.

> **Status: not run on this cluster.** The platform parts this guide relies on
> (the `data` namespace, the quota, the policies, the `s3-data` secret, the
> `strata-local` storage class, logs, metrics and backups) are deployed and
> tested. The data-layer commands below are a plan to follow and adapt: chart
> values change between versions, so read each chart's `values.yaml` before
> you install it.

## What you build

```
Postgres (orders table)
   │  every INSERT / UPDATE / DELETE is written to the WAL
   ▼
Debezium Server ── reads the WAL through logical replication ──► Redpanda topic
                                                                     │
                                         a small Python consumer ◄───┘
                                                   │ appends batches
                                                   ▼
                              Iceberg table, Parquet files in the Garage "data" bucket
                                                   │
                                                   ▼
                                       DuckDB (or Trino) runs SQL on it
```

| Part | Role | Why this one |
|---|---|---|
| Postgres (CloudNativePG) | The source system, and the Iceberg catalog | An operator gives you failover logic, backups and monitoring as Kubernetes objects |
| Debezium Server | Turns database changes into events | One pod, no Kafka Connect cluster to run |
| Redpanda | The event log (Kafka API) | One process, no ZooKeeper or KRaft quorum, starts in ~1 GiB |
| Python consumer + PyIceberg | Writes events to Iceberg | Small, readable code. You can see every step of a lakehouse write |
| Iceberg on Garage | The table format and the object store | Open tables with snapshots and schema evolution, on S3 you already have |
| DuckDB | Queries the table | Runs anywhere and needs no server. Trino is optional if memory allows |

## What the platform already gives you

| You need | It is already there | Where |
|---|---|---|
| A namespace | `data`, labelled `strata.io/workload=true` | [`platform/manifests/base/namespaces.yaml`](../platform/manifests/base/namespaces.yaml) |
| A resource budget | ResourceQuota: 3 CPU and 5 GiB requested, 7 GiB limits, 20 GiB of PVCs | [`data-limits.yaml`](../platform/manifests/base/data-limits.yaml) |
| Defaults for pods without resources | LimitRange: 50m / 128 MiB requested, 512 MiB limit | same file |
| Rules | Pods may not be privileged, use host paths, host networking or ports, or the `latest` tag | [`policies/pod-security.yaml`](../platform/manifests/policies/pod-security.yaml) |
| Disks | StorageClass `strata-local` (backed up by Velero) | [`storage.yaml`](../platform/manifests/base/storage.yaml) |
| An S3 bucket | Garage bucket `data` (8 GiB quota). Secret `data/s3-data` holds `S3_ENDPOINT`, `S3_REGION`, `S3_BUCKET`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` | [`ansible/roles/object_store`](../ansible/roles/object_store/) |
| Logs | Every container's output goes to Loki. In Grafana, query `{namespace="data"}` | [`platform/values/alloy.yaml`](../platform/values/alloy.yaml) |
| Metrics | Prometheus picks up any `ServiceMonitor` or `PodMonitor` in any namespace | [`platform/values/monitoring.yaml`](../platform/values/monitoring.yaml) |
| Backups | Velero backs up every namespace, PVCs included, each day at 03:00 (kept 7 days) | [`platform/values/velero.yaml`](../platform/values/velero.yaml) |

Budget for the data layer (what you can request inside the quota):

| Part | Memory request | Memory limit |
|---|---|---|
| CloudNativePG operator | runs in its own namespace, ~100 MiB | |
| Postgres, 1 instance | 512 MiB | 1 GiB |
| Redpanda, 1 broker | 1.5 GiB | 2 GiB |
| Debezium Server | 384 MiB | 768 MiB |
| Consumer | 256 MiB | 512 MiB |
| **Total in `data`** | **~2.6 GiB** of 5 GiB | **~4.3 GiB** of 7 GiB |

That leaves room for a single-node Trino later (about 2 GiB).

## Before you start

```bash
make -C ~/I3/Projects/Strata tunnel       # leave it running in its own terminal
export KUBECONFIG=~/.config/strata/kubeconfig
kubectl -n data describe quota data        # what is used and what is left
```

Two ways to deploy, and you will use both:

1. **Learn with kubectl and helm.** You install a part by hand, look at it,
   break it and fix it. Nothing is in git yet.
2. **Make it permanent with Argo CD.** Once a part works, add an Application
   to `platform/apps/`, the same way the platform parts are written (a chart
   with values from `platform/values/`, or a folder of manifests). After you
   push, Argo CD keeps it in the state git describes. If you change it by
   hand, Argo CD reverts the change.

When the policies refuse something, the error says which rule failed, for
example `Policy disallow-privileged-and-host-access failed: Privileged
containers are not allowed.` Fix the values, don't loosen the policy: every
part in this guide can run without host access.

## Step 1: Postgres with CloudNativePG

**What it does.** CloudNativePG is an operator. You describe a `Cluster`
object, and it creates the Postgres pods, services, users and backups and
keeps them running.

**Why logical replication.** Debezium reads changes from Postgres's
write-ahead log (WAL). This needs `wal_level=logical` and a user with the
`REPLICATION` attribute.

```bash
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm search repo cnpg/cloudnative-pg          # pick the current version and pin it
helm install cnpg cnpg/cloudnative-pg -n cnpg-system --create-namespace --version <pinned>
```

```yaml
# data/postgres.yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: shop, namespace: data}
spec:
  instances: 1
  storage: {size: 4Gi, storageClass: strata-local}
  postgresql:
    parameters:
      wal_level: logical          # needed by Debezium
      max_replication_slots: "4"
      max_wal_senders: "4"
  bootstrap:
    initdb:
      database: shop
      owner: app
      postInitApplicationSQL:
        - CREATE TABLE orders (id serial PRIMARY KEY, customer text, amount numeric(10,2), status text, updated_at timestamptz DEFAULT now());
        - ALTER TABLE orders REPLICA IDENTITY FULL;   # UPDATE/DELETE events carry the old row too
        - CREATE PUBLICATION dbz FOR TABLE orders;
        - ALTER ROLE app WITH REPLICATION;
  resources:
    requests: {cpu: 100m, memory: 512Mi}
    limits: {memory: 1Gi}
  monitoring:
    enablePodMonitor: true        # Prometheus scrapes Postgres metrics
```

```bash
kubectl apply -f data/postgres.yaml
kubectl -n data get cluster shop -w                 # wait for "Cluster in healthy state"
kubectl -n data get secret shop-app -o jsonpath='{.data.uri}' | base64 -d; echo   # the app user's connection string
```

**Check it:** `kubectl -n data exec -it shop-1 -- psql -U postgres shop -c '\dt'`
shows `orders`.

## Step 2: Redpanda, the event log

**What it does.** Redpanda stores events in topics, in order, and lets
several readers each keep their own position. It speaks the Kafka protocol,
so Debezium and the Python consumer use ordinary Kafka clients.

**Why one broker.** A single broker can't survive its own loss. It is enough
to learn the model: topics, partitions, offsets and consumer groups.

```bash
helm repo add redpanda https://charts.redpanda.com
helm search repo redpanda/redpanda            # pin the current version
helm show values redpanda/redpanda --version <pinned> > /tmp/redpanda-values.yaml   # read it
```

Values to set (check the names against the file you just saved):

```yaml
# data/redpanda-values.yaml
statefulset:
  replicas: 1
resources:
  cpu: {cores: 1}
  memory:
    container: {max: 2Gi}
storage:
  persistentVolume: {enabled: true, size: 6Gi, storageClass: strata-local}
external: {enabled: false}       # stays inside the cluster; NodePorts would need host ports
tls: {enabled: false}            # in-cluster only; turn it on with cert-manager later
tuning: {tune_aio_events: false} # the tuner needs a privileged container, which the policy refuses
console: {enabled: true}         # a web UI to browse topics (port-forward to see it)
monitoring: {enabled: true}      # creates a ServiceMonitor
```

```bash
helm install redpanda redpanda/redpanda -n data --version <pinned> -f data/redpanda-values.yaml
kubectl -n data exec -it redpanda-0 -c redpanda -- rpk cluster health
kubectl -n data exec -it redpanda-0 -c redpanda -- rpk topic create test && \
kubectl -n data exec -it redpanda-0 -c redpanda -- rpk topic produce test   # type a line, Ctrl+D
```

If the pod is refused, read the event (`kubectl -n data get events`) and turn
off the feature that asks for privileges.

## Step 3: Debezium Server, from WAL to events

**What it does.** Debezium opens a logical replication slot in Postgres,
decodes every committed change and writes it as a JSON event to the Redpanda
topic `shop.public.orders`. The slot remembers its position, so a restart
continues where it stopped.

```yaml
# data/debezium.yaml (a ConfigMap with application.properties and a Deployment)
apiVersion: v1
kind: ConfigMap
metadata: {name: debezium, namespace: data}
data:
  application.properties: |
    debezium.source.connector.class=io.debezium.connector.postgresql.PostgresConnector
    debezium.source.plugin.name=pgoutput
    debezium.source.publication.name=dbz
    debezium.source.slot.name=debezium
    debezium.source.database.hostname=shop-rw
    debezium.source.database.port=5432
    debezium.source.database.user=app
    debezium.source.database.password=${PGPASSWORD}
    debezium.source.database.dbname=shop
    debezium.source.topic.prefix=shop
    debezium.source.offset.storage=org.apache.kafka.connect.storage.MemoryOffsetBackingStore
    debezium.sink.type=kafka
    debezium.sink.kafka.producer.bootstrap.servers=redpanda.data.svc:9093
    debezium.sink.kafka.producer.key.serializer=org.apache.kafka.common.serialization.StringSerializer
    debezium.sink.kafka.producer.value.serializer=org.apache.kafka.common.serialization.StringSerializer
    debezium.format.value=json
    debezium.format.value.schemas.enable=false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: debezium, namespace: data}
spec:
  replicas: 1
  selector: {matchLabels: {app: debezium}}
  template:
    metadata: {labels: {app: debezium}}
    spec:
      containers:
        - name: debezium
          image: quay.io/debezium/server:<pinned-version>   # a tag, never latest (policy)
          env:
            - name: PGPASSWORD
              valueFrom: {secretKeyRef: {name: shop-app, key: password}}
          resources:
            requests: {cpu: 100m, memory: 384Mi}
            limits: {memory: 768Mi}
          volumeMounts: [{name: conf, mountPath: /debezium/config}]
      volumes:
        - name: conf
          configMap: {name: debezium}
```

Two things to look at here:

- `MemoryOffsetBackingStore` keeps Debezium's position only in memory, but
  Postgres's replication slot also remembers it. For a durable setup, store
  offsets in a file on a PVC or in a Redpanda topic.
- The Kafka port (`9093` above) depends on the Redpanda chart's listener
  settings. Check it with `kubectl -n data get svc redpanda`.

**Check it:** insert a row and watch the event arrive.

```bash
kubectl -n data exec -it shop-1 -- psql -U postgres shop -c "INSERT INTO orders (customer, amount, status) VALUES ('ada', 42.50, 'new');"
kubectl -n data exec -it redpanda-0 -c redpanda -- rpk topic consume shop.public.orders -n 1
```

The event has `before`, `after` and `op` (`c` create, `u` update, `d` delete)
fields. That is the change stream.

## Step 4: the consumer that writes Iceberg

**What it does.** A small Python program reads events from the topic in
batches and appends them to an Iceberg table. Iceberg keeps the data as
Parquet files in the Garage bucket. The metadata (which files make up which
snapshot) goes in a catalog: here the same Postgres, through PyIceberg's SQL
catalog.

**Why commit offsets after writing.** The consumer commits its Kafka offset
only once the Iceberg append has succeeded. A crash between the two can
replay a batch, which gives you at-least-once delivery. Handling that
(deduplicating by `id` and source LSN, or using `MERGE` from an engine) is a
good exercise in its own right.

```python
# consumer/main.py (dependencies: confluent-kafka, pyiceberg[s3fs,sql-postgres], pyarrow)
import json, os
import pyarrow as pa
from confluent_kafka import Consumer
from pyiceberg.catalog.sql import SqlCatalog

catalog = SqlCatalog(
    "shop",
    uri=os.environ["CATALOG_URI"],                     # postgresql+psycopg2://app:...@shop-rw:5432/shop
    warehouse=f"s3://{os.environ['S3_BUCKET']}/warehouse",
    **{
        "s3.endpoint": os.environ["S3_ENDPOINT"],      # Garage on the Proxmox host
        "s3.region": os.environ["S3_REGION"],
        "s3.access-key-id": os.environ["AWS_ACCESS_KEY_ID"],
        "s3.secret-access-key": os.environ["AWS_SECRET_ACCESS_KEY"],
        "s3.path-style-access": "true",                # Garage serves buckets by path
    },
)
schema = pa.schema([("id", pa.int64()), ("customer", pa.string()), ("amount", pa.float64()),
                    ("status", pa.string()), ("op", pa.string()), ("ts_ms", pa.int64())])
catalog.create_namespace_if_not_exists("shop")
table = catalog.create_table_if_not_exists("shop.orders_changes", schema=schema)

consumer = Consumer({"bootstrap.servers": os.environ["KAFKA"], "group.id": "iceberg-writer",
                     "enable.auto.commit": False, "auto.offset.reset": "earliest"})
consumer.subscribe(["shop.public.orders"])
while True:
    msgs = consumer.consume(num_messages=500, timeout=10)
    rows = []
    for m in msgs:
        if m.error() or m.value() is None:
            continue
        e = json.loads(m.value())
        row = e["after"] or e["before"]                 # a delete has only "before"
        rows.append({"id": row["id"], "customer": row["customer"], "amount": float(row["amount"]),
                     "status": row["status"], "op": e["op"], "ts_ms": e["ts_ms"]})
    if rows:
        table.append(pa.Table.from_pylist(rows, schema=schema))   # one Iceberg snapshot per batch
        consumer.commit(asynchronous=False)                      # only after the write succeeded
```

Note that `numeric` columns can come out of Debezium as encoded bytes unless
you set `debezium.source.decimal.handling.mode=double` in Step 3. Set it.

Build the image, push it to a registry the cluster can pull from (GHCR works:
`ghcr.io/<you>/strata-consumer:<tag>`), then run it as a Deployment.
It reads its settings from the platform's `s3-data` secret:

```yaml
envFrom:
  - secretRef: {name: s3-data}       # S3_ENDPOINT, S3_REGION, S3_BUCKET and the key
env:
  - {name: KAFKA, value: redpanda.data.svc:9093}
  - name: CATALOG_URI
    valueFrom: {secretKeyRef: {name: shop-app, key: uri}}   # needs the postgresql+psycopg2:// prefix
```

## Step 5: query the table

**DuckDB** reads Iceberg directly from S3. Run it in a throwaway pod in
`data` (it can reach Garage at `10.10.10.1:3900`; your laptop can't):

```sql
INSTALL iceberg; LOAD iceberg; INSTALL httpfs; LOAD httpfs;
CREATE SECRET garage (TYPE s3, KEY_ID '...', SECRET '...', ENDPOINT '10.10.10.1:3900',
                      URL_STYLE 'path', USE_SSL false, REGION 'garage');
SELECT op, count(*) FROM iceberg_scan('s3://data/warehouse/shop.db/orders_changes') GROUP BY op;
```

Use the latest `metadata.json` path from the catalog if `iceberg_scan` needs
it (`table.metadata_location` in PyIceberg prints it).

**Then build the current state from the change log.** For each `id`, take the
row with the highest `ts_ms`, and drop the ids whose last event is `d`. That
query is the core of every CDC lakehouse.

## Step 6: make it production-shaped

Once it works by hand:

1. **GitOps.** Put each part in git, either as `platform/apps/<name>.yaml`
   Applications or as a separate `workloads/` root app, and delete the hand
   installs. Push, and watch Argo CD create them.
2. **Secrets.** Any new secret (for example a registry pull secret) goes
   through Sealed Secrets: `kubectl create secret ... --dry-run=client -o
   yaml | kubeseal --cert ~/.config/strata/sealed-secrets.crt -o yaml`.
3. **Monitoring.** Postgres and Redpanda already export metrics. Add a
   Grafana dashboard for consumer lag (Redpanda's `consumer_group_lag`
   metric) and an alert when it grows.
4. **Backups.** Velero already backs up `data` every night. Test a restore
   of it with the same method as `scripts/restore-test.sh`. CloudNativePG can
   also back up Postgres to the `data` bucket (`spec.backup.barmanObjectStore`).
5. **Failure drills.** Kill each pod and watch what happens: Debezium resumes
   from the slot, the consumer replays from its committed offset, and Postgres
   restarts on its PVC. Write down what you saw.

## Clean up

```bash
helm -n data uninstall redpanda
kubectl -n data delete deploy debezium consumer --ignore-not-found
kubectl -n data delete cluster shop
```

A logical replication slot left behind keeps WAL forever and fills the
Postgres disk. Deleting the `Cluster` removes it. If you keep Postgres and
remove Debezium, drop the slot with
`SELECT pg_drop_replication_slot('debezium');`.
