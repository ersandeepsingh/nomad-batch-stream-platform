# nomad-batch-stream-platform

A HashiCorp Nomad platform running two ML services with deliberately different runtime shapes: a batch
bulk-scoring API (`batch-scorer`) and a streaming classifier (`fraud-scorer`). The models are trivial by
design. The system around them — placement, service discovery, durable state, failure handling,
backpressure, rollouts and observability — is the point.

> **Status: Parts 1–3 and observability are complete.** `make up && make deploy && make demo` is
> the documented sequence. The five-scene walkthrough is [`DEMO.md`](DEMO.md).
>
> Requirement tracking is in [`docs/acceptance.md`](docs/acceptance.md); decisions live in
> [`ADRs.md`](ADRs.md).

---

## Developer commands

`make` is the only entry point. Run `make help` for this list at the terminal.

Every listed target is implemented except where a row still says reserved.

| Command | Status | Purpose |
|---|---|---|
| `make help` | Implemented | List every target with a one-line explanation. Default goal. |
| `make versions` | Implemented | Print the pinned tool and runtime versions from `versions.env`. |
| `make doctor` | Implemented | Diagnose the local toolchain. Reports every missing tool at once; installs nothing. |
| `make tree` | Implemented | Print the repository tree, excluding generated and ignored paths. |
| `make validate` | Implemented | Run every offline check: layout, pins, shell syntax. |
| `make validate-layout` | Implemented | Assert the scaffold files and directories exist and the assignment reference stays ignored. |
| `make validate-pins` | Implemented | Assert version pins are exact, complete and non-floating. |
| `make validate-shell` | Implemented | Parse every shell script with `bash -n`. |
| `make ci` | Implemented | What CI runs. Currently an alias for `validate`. |
| `make clean` | Implemented | Remove generated build directories. Never touches `data/` or `ml/artifacts/`. |
| `make up` | Implemented | Bring up the Nomad cluster: 1 server + 3 clients in a Lima VM. Idempotent. |
| `make cluster-status` | Implemented | Assert the cluster shape. Exits non-zero if it is wrong. |
| `make vm-shell` | Implemented | Open a shell inside the cluster VM. |
| `make down` | Implemented | Stop the cluster. Durable data survives. |
| `make destroy` | Implemented | Delete the VM and all its state. Prompts unless `FORCE=1`. |
| `make deploy` | Implemented | Deploy datastores, observability, migrations, then batch and fraud services. Idempotent. |
| `make platform-status` | Implemented | Assert the data layer and both services work. Exits non-zero if they do not. |
| `make data` | Implemented | Download the datasets into `data/`. Never committed; refuses to run if `data/` is not ignored. |
| `make train` | Implemented | Train both models and export the committed JSON artifacts plus parity fixtures. |
| `make test` | Implemented | `go vet` plus the tests. Parity against scikit-learn is the important one. |
| `make build` | Implemented | Build the service images inside the cluster VM, models baked in. |
| `make stage-replay` | Implemented | Copy `card_replay.csv` onto the cluster `replaydata` volume. |
| `make load-labels` | Implemented | Load held-out `is_fraud` labels into `ground_truth`. |
| `make replay` | Implemented | Dispatch the fraud producer and wait for the consumer to drain. |
| `make demo` | Implemented | Run the five-scene walkthrough in [`DEMO.md`](DEMO.md). |

`down`, `clean` and `destroy` are deliberately distinct: `down` stops workloads, `clean` removes
generated build output, `destroy` discards the environment and its state.

`make validate` and `make ci` run fully offline. They need no network, no cluster and no Docker daemon,
and they do not modify the repository.

### Version pins

All versions live in [`versions.env`](versions.env), read by both the Makefile and the scripts. Nothing
floats: `latest`, `stable`, wildcards and pre-release suffixes are rejected by `make validate-pins`.
Rationale is in [`docs/assumptions.md`](docs/assumptions.md).

---

## Architecture

> TODO — narrative summary. The diagram and component-by-component walkthrough live in
> [`docs/architecture.md`](docs/architecture.md); this section is the two-paragraph version plus the
> table below.

**Shape:** a single Lima VM (`vz`, arm64, 4 vCPU, 8 GiB) running four Nomad 2.0.4 agents as systemd
services — one server and three clients. `client-1` is the data node (Postgres, Redis, Traefik,
Prometheus, Grafana, and the static host volumes they need); `client-2` and `client-3` are
interchangeable compute nodes. Traefik v3 will be the only external ingress, discovering routes from
Nomad service registrations.

The three clients are not decorative. Only `client-1` declares host volumes, so the scheduler physically
cannot place a stateful job anywhere else — verified with a probe job whose rejection reasons named
`missing compatible host volumes` and `${node.class} = compute` directly.

| Component | Role | Placement | Built? |
|---|---|---|---|
| Nomad server | Scheduling, state, Nomad variables, native service discovery | `server-1` | **Yes** |
| Nomad clients | 1 × `data`, 2 × `compute`, with declared capacity slices | `client-1..3` | **Yes** |
| Static host volumes | `pgdata`, `redisdata` on `client-1`; `replaydata` on every client | `client-1` / all | **Yes** |
| PostgreSQL 17.11 | Batch job queue, batch results, fraud alerts, ground truth | `client-1` (host volume) | **Yes** |
| Redis 8.6.5 | Transaction event stream + consumer group | `client-1` (host volume) | **Yes** |
| Schema migrations | Forward-only SQL, run as a deployment step | compute node | **Yes** |
| Traefik 3.7.7 | Sole ingress; routes from the Nomad provider | `client-1` | **Yes** |
| `batch-scorer` API | Accepts jobs, reports status, serves results | compute nodes | **Yes** |
| `batch-scorer` workers | Drain the Postgres chunk queue, 3 allocations | compute nodes | **Yes** |
| `fraud-producer` | Replays the card dataset at a configurable rate | compute nodes | **Yes** |
| `fraud-consumer` | Consumer group member + synchronous `/score` endpoint | compute nodes | **Yes** |
| Prometheus / Grafana | Metrics scrape and the one dashboard | `client-1` | No |

Why one VM rather than four: the development host is an Apple M1 Pro where Vagrant has no good
open-source provider and four VMs did not fit on disk. The assignment explicitly permits three clients
"even if they sit on one host". Reasoning belongs in ADR-002; the consequences are in
[`docs/architecture.md`](docs/architecture.md).

---

## Prerequisites

Run `make doctor` to check all of these at once. It reports everything missing together and installs
nothing.

| Tool | Needed for | Notes |
|---|---|---|
| [Lima](https://lima-vm.io) 2.x | `make up` | The only virtualization dependency. `brew install lima` |
| `jq`, `curl` | `make cluster-status`, demos | |
| `bash`, `make`, `git` | everything | macOS ships GNU Make 3.81, which is fine — see below |
| Nomad CLI | optional | Only if you want to drive the cluster from the host. `make cluster-status` and `make vm-shell` work without it |
| Docker | optional on the host | The cluster runs its own daemon inside the VM |
| Go 1.26 | `make build` | Not yet used |
| Python 3.13 | `make data`, `make train` | Not yet used |

**Host resource budget:** the VM takes 4 vCPU and 8 GiB while running. Disk is the tighter constraint:
budget roughly 3 GB for the cached Ubuntu image plus 2 GB and growing for the VM disk. `make up` warns
if the volume has under 12 GB free. Adjust `cpus`/`memory` in
[`infra/lima/nomad-cluster.yaml`](infra/lima/nomad-cluster.yaml) — but if you do, update
`cpu_total_compute` and `memory_total_mb` in `infra/nomad/client-*.hcl` to match, or the scheduler's
view of the cluster will drift from what the VM actually has.

**Apple Silicon:** this is the target platform and works natively via Virtualization.framework, no
emulation. On an x86 host the same template resolves an amd64 image and the provisioner picks the amd64
Nomad build; that path is written but untested.

---

## Clean-checkout bring-up

```bash
git clone <repo-url>
cd nomad-batch-stream-platform

make doctor
make validate
make up && make cluster-status
make data
make build && make deploy && make platform-status
make stage-replay && make load-labels
make demo
```

`make demo` is the five scenes in [`DEMO.md`](DEMO.md): cluster up, a 120k-row batch
submitted and completed, a worker killed mid-job, the stream replaying with lag
visible, and one rolling deploy. It exits non-zero if any assertion fails.

**Expected end state after `make up`:**

```
== Client nodes ==
  NAME       CLASS     STATUS   ELIGIBLE   HEALTHY DRIVERS
  client-1   data      ready    eligible   docker,exec
  client-2   compute   ready    eligible   docker,exec
  client-3   compute   ready    eligible   docker,exec
ok    3 client(s) ready
ok    docker driver healthy on 3 client(s)

== Static host volumes ==
ok    on client-1 (data): pgdata, redisdata

== Result ==
ok    cluster matches the expected shape: 1 server, 3 clients, 1 data + 2 compute
```

The Nomad API and web UI are at <http://127.0.0.1:4646>. With the CLI installed:

```bash
export NOMAD_ADDR=http://127.0.0.1:4646
nomad node status
```

`make up` is idempotent — safe to re-run after a partial failure. A full `make destroy && make up`
rebuilds the cluster from nothing in about 70 seconds once the Ubuntu image is cached.

**Expected end state after `make deploy`:**

```
== Job placement ==
  JOB          STATUS     NODE       NODE CLASS
  postgres     running    client-1   data
  redis        running    client-1   data

== Nomad native service discovery ==
ok    postgres registered at 192.168.5.15:5432
ok    redis registered at 192.168.5.15:6379

== Traefik ingress ==
ok    Nomad provider connected (providers: Nomad)
ok    no ingress route exists for postgres or redis
ok    no static route file: every route comes from Nomad service tags

ok    answers SQL: PostgreSQL 17.11 on aarch64-unknown-linux-musl
ok    migration 001_batch applied
ok    migration 002_fraud applied
ok    answers PING
ok    AOF persistence enabled
ok    no literal password in any jobspec
```

Both jobs are pinned to `client-1` by their host volume claims, not by preference — the scheduler
rejects the compute nodes with `missing compatible host volumes`.

### Schema migrations

Forward-only SQL in `db/migrations/`, applied by a `db-migrate` batch job that `make deploy` submits and
blocks on. If migrations fail, the deploy fails.

Three properties, each verified rather than asserted:

- **Idempotent.** First deploy reports `2 applied, 0 already present`; every deploy after reports
  `0 applied, 2 already present`.
- **Immutable.** Each migration's SHA-256 is recorded. Editing an already-applied file aborts the deploy
  with a checksum diff rather than silently diverging environments.
- **Wired.** Adding `db/migrations/003_x.sql` without a matching template block in the job fails
  `make validate-layout` offline — otherwise the migration would simply never run, with no error
  anywhere.

Adding a migration means writing the `.sql` **and** adding its `template` block to
`infra/jobs/db-migrate.nomad.hcl`. Migration DDL must be idempotent (`CREATE TABLE IF NOT EXISTS`),
because concurrent runners can re-execute it before finding the version already recorded.

### Ingress

Traefik 3.7.7 is the only way into the cluster. There is **no static route file anywhere in this
repository** — every flag in `infra/jobs/traefik.nomad.hcl` configures entrypoints, the provider and
observability, and not one of them names a route, a host or a backend.

A service becomes routable by carrying tags:

```hcl
service {
  provider = "nomad"
  name     = "batch-api"
  port     = "http"
  tags = [
    "traefik.enable=true",
    "traefik.http.routers.batch.rule=Host(`batch.localhost`)",
    "traefik.http.routers.batch.entrypoints=web",
  ]
}
```

| URL | What |
|---|---|
| <http://127.0.0.1:8080> | The `web` entrypoint — all application traffic |
| <http://127.0.0.1:8081> | Dashboard, API, `/ping`, `/metrics` |

Two properties worth stating, both verified rather than assumed:

- **`exposedByDefault` is set to `false`.** It defaults to **true**, which would publish an HTTP route
  for every registered Nomad service — including PostgreSQL and Redis, putting the database behind the
  public entrypoint. `make platform-status` asserts no such route exists.
- **Allocations are unreachable from outside.** Lima forwards only `:80` and `:8081` and has a catch-all
  `ignore` rule for everything else. A request through Traefik succeeds; a direct request to an
  allocation's dynamic port is refused. Note this is enforced at the VM boundary, not by the cluster
  (gap G16).

Traefik runs with `network_mode = "host"`. That is load-bearing: Nomad's docker driver publishes ports
on the node's own IP rather than `0.0.0.0`, and Lima's forwarder skips those — it logs
`Not forwarding TCP 192.168.5.15:80` and the ingress is silently unreachable from the host.

### The model, and how it crosses into Go

Training is Python; serving is Go. The model crosses that boundary as JSON — vocabulary, IDF vector and
coefficient matrix — with the forward pass written by hand in `services/shared/model`. No ONNX, no
native runtime, and no Python interpreter in any service image.

```bash
make data    # AG News -> data/ (git-ignored, 120,000 train rows)
make train   # -> ml/artifacts/agnews.json (committed, 5.6 MB)
make test    # asserts the Go forward pass matches scikit-learn
```

Accuracy is **0.9180**, reported once and never tuned — the brief is explicit that model quality is not
being evaluated.

The cost of hand-writing the forward pass is that the TF-IDF transform now exists twice, in two
languages, and the two can drift apart silently. That is what the parity test is for:

```
parity holds across 200 cases; worst probability delta 2.22e-16 (tolerance 1e-06)
```

That is floating-point epsilon — numerically identical, not merely close. Full probability
distributions are compared, not just labels, because a label can be right while the transform is
subtly wrong.

Two things that would otherwise have been silently wrong:

- **Go's regexp cannot express scikit-learn's tokenizer.** RE2's `\b` and `\w` are ASCII-only, so a
  direct translation of `(?u)\b\w\w+\b` splits `café` into `caf`. The tokenizer is a rune scan
  exploiting that the pattern means "maximal runs of word characters, length ≥ 2".
- **`Load` refuses artifacts it cannot faithfully score.** Enable `sublinear_tf` in the training script
  and the service will not start, rather than starting and scoring with the wrong maths.

### Secrets

The PostgreSQL password is generated inside the guest by `make deploy`, written straight into the
`nomad/jobs` Nomad variable, and never printed, never written to a host file, and never passed as a
command-line argument. Jobspecs read it at render time:

```hcl
template {
  destination = "secrets/db.env"
  env         = true
  data        = "{{ with nomadVar \"nomad/jobs\" }}POSTGRES_PASSWORD={{ .postgres_password }}{{ end }}"
}
```

`make validate-layout` greps `infra/jobs/` for literal credentials and fails if it finds one. No Vault.

To read it yourself: `limactl shell nomad-cluster -- nomad var get -item=postgres_password nomad/jobs`

### Cluster lifecycle

Three verbs, deliberately distinct:

| Command | Stops workloads | Removes build output | Discards cluster state |
|---|---|---|---|
| `make down` | yes | no | **no** — durable data survives |
| `make clean` | no | yes | no |
| `make destroy` | yes | no | **yes** — deletes the VM; prompts unless `FORCE=1` |

---

## Deployment

> TODO — what `make deploy` actually does, in order, and how to run each step by hand.

- Job submission order and why it matters — TODO
- Schema migrations as a deployment step, not a manual one — TODO
- Secrets: seeding the Postgres password into Nomad variables — TODO
- Where the images come from and how they reach the clients — TODO
- Rollback — TODO

---

The walkthrough an evaluator can copy is [`DEMO.md`](DEMO.md). The sections
below are the same scenes with the numbers from the first verified runs.

## Batch demo

```bash
make data            # AG News -> data/
make build && make deploy

# NDJSON of the 120,000-row training split
.venv/bin/python -c "
import pandas as pd, json
for t in pd.read_parquet('data/agnews_train.parquet')['text']:
    print(json.dumps(str(t)))
" > data/agnews_train.ndjson

curl -X POST http://127.0.0.1:8080/batch/jobs \
  -H 'Content-Type: application/x-ndjson' \
  -H 'Idempotency-Key: agnews-full-120k' \
  --data-binary @data/agnews_train.ndjson
```

**Observed:**

```
{"chunks":60,"ingest_ms":1960,"job_id":"e3306963-…","status":"queued","total_rows":120000}
```

The POST returns in **2 seconds**. Polling immediately afterwards shows the work is genuinely
asynchronous — the response came back long before the rows were scored:

```
{"status":"running","total_rows":120000,"scored_rows":6000,
 "chunks":{"total":60,"pending":57,"claimed":0,"done":3,"failed":0}}
```

Throughput is roughly **5,500 rows/sec per worker** (mean chunk time 0.363 s for 2,000 rows, measured
over 300 chunks), so three workers finish 120,000 rows in a few seconds.

### Retrying is safe

`POST /jobs` with the same `Idempotency-Key` returns the **original** job id and `200` instead of
creating a second job. A unique index on `batch_jobs.idempotency_key` is the actual mechanism — the
pre-check is only an optimisation, and two simultaneous retries are resolved by the index.

Omit the header and the response says so explicitly:

```json
"warning": "no Idempotency-Key header was sent; retrying this request would create a second job"
```

---

## Worker-failure demo

Kill a worker mid-job and show the job still completes exactly once.

```bash
# submit 120k, then SIGKILL a worker while chunks are in flight
ALLOC=$(nomad job allocs -json batch-worker | jq -r '[.[]|select(.ClientStatus=="running")][0].ID')
nomad alloc signal -s SIGKILL "$ALLOC"
```

**Observed** — worker killed at 18,000/120,000 rows with 3 chunks claimed:

```
t=  0s  running  scored=100000  done=50 claimed=2 pending= 8 failed=0
t=  6s  running  scored=118000  done=59 claimed=1 pending= 0 failed=0
   …stalled at 118,000 for exactly 60 seconds…
t= 63s  done     scored=120000  done=60 claimed=0 pending= 0 failed=0
```

The stall is **exactly `BATCH_LEASE` (60 s)**, which is the design working rather than a coincidence.
The dead worker held chunk 46; nothing could touch it until its lease expired, at which point the claim
query — which selects `status = 'pending' OR lease_expires_at < now()` — made it claimable again and a
survivor picked it up:

```json
{"msg":"chunk reclaimed after a previous attempt","chunk":46,"attempt":2}
```

**The invariant that matters**, with chunk 46 having been executed twice:

```
 rows  | distinct_rows | unscored
120000 |    120000     |    0
```

Recovery needs no reaper process and no heartbeat protocol — lease expiry *is* the recovery. Correctness
when a chunk runs twice comes from the composite primary key on `batch_items`, not from the lease: the
lease only bounds how often it happens.

**The cost, stated plainly:** recovery latency equals the lease duration. A shorter lease recovers
faster but risks declaring a slow-but-alive worker dead, which wastes work. 60 s against a 0.363 s mean
chunk time is deliberately conservative.

---

## Fraud replay demo

The producer is a parameterized Nomad batch job. It reads `card_replay.csv` (the label is still in
the file), **strips `is_fraud`**, and `XADD`s to the `transactions` stream. Labels live in
`ground_truth` and nothing on the serving path reads that table.

```bash
make stage-replay
make load-labels
make replay ARGS="rate=max limit=50000 reset=1"
curl -sS -X POST http://127.0.0.1:8080/fraud/score \
  -H 'Content-Type: application/json' \
  -d '{"trans_num":"0b242abb623afc578575680df30655b9","unix_time":1325376018,"cc_num":"2703186189652095","amt":4.97,"category":"misc_net","merchant":"fraud_Rippin, Kub and Mann","city_pop":3495,"lat":36.0788,"long":-81.1781,"merch_lat":36.011293,"merch_long":-82.048315}'
```

`--rate` is `wall` (dataset time), `100x`, or `max` (as fast as Redis accepts).

**What a 50,000-event `max` replay actually did:**

```
XLEN transactions                         50000
XINFO GROUPS fraud-scorers  lag           0
processed_transactions count / distinct   50000 / 50000
fraud_alerts                              536
ground_truth join                         tp=145  fp=391  fn=303
POST /fraud/score                         score=0.093  flagged=false  threshold=0.874
XRANGE sample                             no is_fraud field
fraud_consumer_lag_entries                0
```

The model is deliberately weak. Threshold 0.874 was chosen once to keep the alert rate under 1% of
traffic — an operational budget, not a statistic. Best precision anywhere on the curve is ~0.15.

**Dedup is not a hope.** Resetting the group's cursor with `XGROUP SETID … 0` re-delivered the same
50k events. `fraud_duplicates_suppressed_total` rose to 25,000 on one replica; the table stayed at
**50,000 distinct `trans_num`**. `XACK` happens only after that insert commits — a unit test fails
the consumer if persist errors and an ack still goes out.

Consumer RSS under load: **3–8 MiB**. The stanza reserves 64 / 128 MB.

---

## Scaling demo

> TODO — two things under this heading.

1. **Batch backpressure** — done, below.
2. **Consumer scaling 1 → 3 → 1** — done, below.

### Consumer scaling 1 → 3 → 1

```bash
nomad job scale fraud-consumer 1
nomad job dispatch -meta rate=max -meta limit=100000 fraud-producer
nomad job scale fraud-consumer 3
# watch: nomad job status fraud-consumer
#        redis-cli XINFO GROUPS transactions
nomad job scale fraud-consumer 1
```

Deployments `1796301d` (→1), `4c05ecf3` (→3), `86de1d29` (→1) all **successful**. At three
consumers: `entries-read=150000`, `lag=0`, `pending=0`. After scale-down: one running allocation,
pending still 0, **100,000 = 100,000** distinct. Redis keeps idle consumer names around; the
number that would indicate a problem is pending, and it stayed zero.

### Batch backpressure

Admission is checked **before the request body is read**, so an overloaded service rejects cheaply
instead of spending IO on an upload it will refuse.

**Oversized single submission** (240,000 rows against `BATCH_MAX_ROWS=200000`):

```
HTTP 413  {"error":"submission exceeds the maximum of 200000 rows"}
```

The limit is enforced mid-stream, so the upload is cut off rather than fully ingested first.

**Queue saturation** — workers scaled to 0, then submit repeatedly:

```
submission 1 -> HTTP 202   queue depth after: 120000
submission 2 -> HTTP 202   queue depth after: 240000
submission 3 -> HTTP 202   queue depth after: 360000
submission 4 -> HTTP 202   queue depth after: 480000
submission 5 -> HTTP 202   queue depth after: 600000
submission 6 -> HTTP 429   queue depth after: 600000
    Retry-After: 30
    queue depth 600000 rows is at or above the limit of 500000; retry after 30s
```

Two details worth noting. Depth is **unchanged** after the rejection, confirming the body was never
ingested. And `/healthz` stayed `200` throughout — the service sheds load rather than degrading, which
is the answer to "what happens on the 50th concurrent 200k-row submission".

The queue-depth threshold is a starting point, not a measured drain rate (gap G2).

---

## Rolling-deployment demo

Nomad's default update strategy assumes a service you can drain connections from. A stream consumer
holds claimed-but-unacked entries instead, so the rollout is built rather than configured:

- `kill_signal = SIGTERM`, `kill_timeout = 45s` (above the 20s drain)
- on SIGTERM the consumer stops reading `>`, finishes its pending list (id `0`), then exits
- `update { max_parallel = 1, health_check = "checks", min_healthy_time = "15s" }`
- `XAUTOCLAIM` is the backstop for a hard kill, **not** the safety mechanism. Safety is
  ack-after-commit plus the `trans_num` primary key.

```bash
# bump SERVICE_VERSION in infra/jobs/fraud-consumer.nomad.hcl, then
make deploy
# or, during an active replay:
nomad job run -var=image_tag=$(cat .tmp-image-tag) infra/jobs/fraud-consumer.nomad.hcl
```

**Consumer v2 (`SERVICE_VERSION=v2`), deployment `7caa1df4`, job version 11:**

```
desired 2  →  placed 1 / healthy 1  →  placed 2 / healthy 2  →  successful
count(*) = count(DISTINCT trans_num) = 100000     (unchanged across the cutover)
POST /fraud/score  →  200 after the new allocations were in the group
```

The batch-api canary half of this demo (a continuous request generator recording zero non-2xx) is
still outstanding.

---

## Observability

Grafana is at [http://127.0.0.1:8080/grafana](http://127.0.0.1:8080/grafana) (anonymous viewer).
Prometheus is at [http://127.0.0.1:8080/prometheus](http://127.0.0.1:8080/prometheus). Both
routes are Traefik PathPrefix tags, not a static file. The dashboard is provisioned from
`infra/grafana/dashboards/platform.json` and answers exactly three questions:

1. **Is it healthy?** — `up` by scrape job, plus `model_info` so a process that is up but
   holding no model is visible.
2. **How far behind is the consumer?** — `fraud_consumer_lag_entries` (Redis's own undelivered
   count) and `fraud_consumer_lag_seconds` (event-time; the shape during a replay is what
   matters, the absolute value against 2019–2020 data is years).
3. **What is the batch throughput?** — `rate(batch_rows_scored_total[1m])` and
   `batch_queue_depth_rows`.

Raw PromQL, for anyone who does not want to open Grafana:

```bash
# 1. healthy?
curl -sG http://127.0.0.1:8080/prometheus/api/v1/query \
  --data-urlencode 'query=up'

# 2. consumer lag
curl -sG http://127.0.0.1:8080/prometheus/api/v1/query \
  --data-urlencode 'query=fraud_consumer_lag_entries'

# 3. batch throughput
curl -sG http://127.0.0.1:8080/prometheus/api/v1/query \
  --data-urlencode 'query=rate(batch_rows_scored_total[1m])'
```

| Metric | Service | Meaning |
|---|---|---|
| `up` | Prometheus | Scrape success. Generated by Prometheus, not by the apps. |
| `model_info` | batch-api, batch-worker, fraud-consumer | Artifact content hash. A missing series means the model did not load. |
| `batch_rows_scored_total` | batch-worker | Rows written. Rate of this is throughput. |
| `batch_queue_depth_rows` | batch-api | Unscored rows still in PostgreSQL. |
| `batch_chunks_processed_total` | batch-worker | Chunks claimed and finished. |
| `batch_expired_leases` | batch-worker | Reclaims after a worker death. |
| `fraud_consumer_lag_entries` | fraud-consumer | Undelivered stream entries (`XINFO GROUPS` lag). |
| `fraud_consumer_lag_seconds` | fraud-consumer | `now − unix_time` of the last event. |
| `fraud_transactions_processed_total` | fraud-consumer | Persisted transactions. |
| `fraud_duplicates_suppressed_total` | fraud-consumer | `ON CONFLICT DO NOTHING` hits. |
| `fraud_alerts_written_total` | fraud-consumer | Rows inserted into `fraud_alerts`. |
| `fraud_entries_reclaimed_total` | fraud-consumer | `XAUTOCLAIM` recoveries. |

Targets are discovered by Prometheus `nomad_sd_configs` against the Nomad HTTP API. A service
is scraped if and only if it carries the `metrics` tag. Postgres and Redis do not.

**Health check philosophy:** `/healthz` is liveness — the process is running. `/readyz` probes
real dependencies (Postgres, Redis, a model `Score` call). Nomad's service check and Traefik
routing both key off `/readyz`, so an allocation that cannot reach its store is taken out of
rotation instead of accepting work it cannot persist. An unconditional `/health` that returns
200 is worse than none, because it would keep a broken allocation in the pool.

---

## Trade-offs

> TODO — the short version. Full records with alternatives and costs are in [`ADRs.md`](ADRs.md).

---

## 100× scaling answer

> TODO — *"This runs on 3 nodes with a toy dataset. Which part breaks first at 100× the volume, and what
> would you change?"*
>
> To be written after the load numbers exist, so the answer cites measurements rather than intuition.

---

## Least-satisfactory component

> TODO — *"Name the piece of this you're least happy with, and what a real version looks like."*
>
> To be written last, and cross-referenced to the "what it costs" section of the relevant ADR.

---

## Repository layout

Run `make tree` for the current state. The scaffold reserves these locations; most are empty until the
milestone that fills them.

| Path | Contents |
|---|---|
| `infra/lima/` | Lima VM definition for the cluster guest |
| `infra/nomad/` | Nomad agent configs, systemd units, release checksums |
| `infra/jobs/` | Nomad jobspecs |
| `infra/traefik/` | Traefik static configuration (entrypoints and the Nomad provider only) |
| `infra/prometheus/` | Prometheus configuration |
| `infra/grafana/` | Grafana provisioning and the dashboard |
| `infra/scripts/` | Cluster provisioning and deployment helpers |
| `services/batch-scorer/` | Service A: the bulk-scoring API and its workers |
| `services/fraud-scorer/` | Service B: the stream consumer and its synchronous `/score` endpoint |
| `services/shared/` | Code shared by both services, including the model forward pass |
| `ml/artifacts/` | Trained JSON model artifacts. **Committed**, deliberately not ignored |
| `ml/fixtures/` | Fixed samples used by the Go-vs-Python parity test |
| `producer/` | The transaction replay producer |
| `load/` | Load generators used to prove the rollout claims |
| `db/migrations/` | Forward-only SQL migrations, run as part of deployment |
| `tests/parity/` | Go scorer versus Python model agreement |
| `tests/integration/` | End-to-end checks against a running cluster |
| `tests/failure/` | Worker-kill, redelivery and graceful-shutdown checks |
| `scripts/` | Repository validation and diagnostic scripts |
| `docs/` | Planning documents |

`data/`, `build/`, `dist/`, `.tmp/`, `.cache/` and `coverage/` are generated, git-ignored, and created
only when a command needs them.

## Further reading

- [`docs/acceptance.md`](docs/acceptance.md) — every assignment requirement mapped to implementation, verification and evidence
- [`docs/assumptions.md`](docs/assumptions.md) — version pins and the portability constraints
- [`docs/architecture.md`](docs/architecture.md) — diagram and component walkthrough
- [`ADRs.md`](ADRs.md) — decision records
- [`AGENTS.md`](AGENTS.md) — where the coding agent was wrong and what was overridden
- [`docs/references/senior-platform-assignment.md`](docs/references/senior-platform-assignment.md) — the original brief
