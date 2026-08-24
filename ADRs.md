# Architecture Decision Records

Nine records. Format the brief asks for: **decision**, **alternatives considered**, **why**, **what it costs**.

> **Write the Why and What it costs sections yourself.** The assignment calls this file the single
> highest-weighted artifact and warns that an agent "will produce ADRs that read beautifully and
> record no decision." Context, the one-line Decision, the Evaluated-on column, and the evidence
> blocks below are facts from the running system. The judgement is not.
>
> A record is not done until **What it costs** names something genuinely uncomfortable. If that
> section reads as a list of advantages, rewrite it.

| ID | Decision | Status |
|---|---|---|
| [ADR-001](#adr-001--go-for-both-services-python-for-training-only) | Go for both services, Python for training only | Accepted — 2026-08-16 |
| [ADR-002](#adr-002--lima-cluster-topology-one-server-three-clients) | Lima cluster topology: one server, three clients | Accepted — 2026-08-17 (supersedes Vagrant) |
| [ADR-003](#adr-003--nomad-native-service-discovery-no-consul) | Nomad-native service discovery, no Consul | Accepted — 2026-08-18 |
| [ADR-004](#adr-004--static-host-volumes-for-stateful-workloads) | Static host volumes for stateful workloads | Accepted — 2026-08-19 |
| [ADR-005](#adr-005--postgresql-as-the-batch-job-queue) | PostgreSQL as the batch job queue | Accepted — 2026-08-20 |
| [ADR-006](#adr-006--redis-streams-as-the-event-broker) | Redis Streams as the event broker | Accepted — 2026-08-21 |
| [ADR-007](#adr-007--at-least-once-delivery-plus-database-deduplication) | At-least-once delivery plus database deduplication | Accepted — 2026-08-22 |
| [ADR-008](#adr-008--model-artifacts-baked-into-images) | Model artifacts baked into images | Accepted — 2026-08-23 |
| [ADR-009](#adr-009--graceful-consumer-rollout) | Graceful consumer rollout | Accepted — 2026-08-24 |

**Status vocabulary:** `Proposed` → `Accepted` after you write Why and Cost. Flip the heading yourself.
A record that was tried and abandoned stays in this file; deleting it destroys the useful part.

**How to finish each record (about 15 minutes each):**

1. Fill **Rejected because** in your own words (one sentence, a cost you refused, not "it was harder").
2. Write **Why** as 4–8 sentences that cite the facts listed under it.
3. Write **What it costs** as 3–5 sentences. At least one must be something you would change with more time.
4. Set Status to `Accepted` and put today's date.

---

## ADR-001 — Go for both services, Python for training only

- **Status:** Accepted
- **Date:** 2026-08-21
- **Relates to:** acceptance S6, A1, X1

### Context

The brief requires Python, Go or Rust, and says training stays in Python regardless. The model
therefore has to cross a language boundary if serving is not Python. Part 2 fans out 120,000 rows
(hard cap 200,000); the concurrency model is what the resource stanzas have to match. Both services
share one language in this repo: `batch-scorer` and `fraud-scorer` are Go; `ml/train_*.py` is
offline only.

### Decision

Go for both services. Python only for `make train`. The model crosses the boundary as committed
JSON (`ml/artifacts/*.json`) with a hand-written forward pass in `services/shared/model`. Different
languages for the two services were not used.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Python end to end (Flask/FastAPI + process pool) | Same API and worker shape; GIL / process-pool fan-out for 120k rows; images would ship a Python runtime and scikit-learn | WRITE |
| Rust end to end (Tokio + `ort`) | Brief names ONNX/`ort` as a real option; also names a native-link afternoon as the thing agents do not rescue | WRITE |
| Go for batch, Python for the fraud consumer | Brief allows a split "if you have a reason"; two deployables, two health stories, two images | WRITE |
| Go service + Python inference sidecar | Local socket; two processes per allocation; `/readyz` now has a third dependency | WRITE |

Model-boundary options, decided here and referenced by ADR-008:

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| ONNX via `skl2onnx` + `onnxruntime_go` | Robust; adds a native runtime to every image and to the build | WRITE |
| JSON coefficients + hand-written forward pass | AG News artifact **5.6 MB**; fraud artifact is ~2 KB of coefficients; logreg is a dot product | WRITE — say why you agree with the brief, not that it agreed with you |
| Python sidecar | Avoids reimplementing maths; pays an extra process forever | WRITE |

### Why

WRITE. Cite these facts; do not invent others:

- Worker peak RSS during a live 120k run: **13.8–19.7 MiB**. API ingesting a 27 MB body: **8.2 MiB**.
  Stanzas were cut from an earlier 256 MB guess after that measurement.
- Parity: AG News **2.22e-16 / 200 cases**; fraud within **1e-9 / 200 cases**.
- Go RE2 cannot express scikit-learn's `(?u)\b\w\w+\b`. The tokenizer is a rune scan. `Load` rejects
  `sublinear_tf`, a different `norm`, or a different `token_pattern`.
- Both services share `services/shared/model`. The consumer and `POST /fraud/score` share one
  `*FraudScorer` in one process.

### What it costs

WRITE. At least one of these has to hurt:

- Two implementations of the same maths that can drift. The parity fixture is the check; it does
  not cover every unicode / punctuation path.
- A new model *shape* (bigrams, a different vectorizer, anything non-linear) is a Go change, not a
  file swap.
- No scikit-learn preprocessing at serve time.

> **Evidence.** The forward pass matches scikit-learn to 2.22e-16 across 200 held-out cases.
> `ml/fixtures/agnews_parity.json` pins scikit-learn's own probability distributions;
> `services/shared/model/model_test.go` replays them.

---

## ADR-002 — Lima cluster topology: one server, three clients

- **Status:** Accepted
- **Date:** 2026-08-21
- **Relates to:** acceptance S1, S7, S8, P1.1
- **Supersedes:** the Vagrant four-VM topology this record originally proposed

### Context

The brief: everything comes up on a machine we control, from a clean checkout, with a documented
command; at least 3 Nomad client agents "even if they sit on one host". Vagrant was never required
— a Vagrantfile, multipass, or docker-compose'd Nomad is all fine.

The host is an Apple M1 Pro, 16 GB RAM. The original proposal was Vagrant with four VMs. That was
abandoned during implementation.

Facts that forced the change:

- Four Ubuntu VMs did not fit on disk (under 10 GB free at the time).
- Vagrant on Apple Silicon has no good open-source provider. VirtualBox 7.1+ is arm64-guest only;
  boxes are scarce. The viable path is QEMU + `socket_vmnet`. Parallels and Fusion cost money.
  Lima was already on the machine.
- Nomad **1.10.5** is the last community release of the 1.10 line. 1.10.6–1.10.14 are
  Enterprise-only. **2.0.0–2.0.4** are community. 2.0.0 has no breaking-changes section (IBM
  Version-Modification-Fix renumbering). Pin is **2.0.4**.

### Decision

One Lima VM (`vmType: vz`, arm64, 4 vCPU, 8 GiB) running four Nomad **2.0.4** agents as systemd
services: one server + three clients. `client-1` is `node.class=data` (host volumes, ingress,
observability). `client-2` and `client-3` are interchangeable `compute`. Capacity is declared
(`cpu_total_compute` / `memory_total_mb`), not fingerprinted.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Vagrant + QEMU + `socket_vmnet`, four VMs | Closest to "real" separate nodes; original plan | WRITE — disk, and the Apple Silicon provider chain |
| Vagrant + VirtualBox, four VMs | Conventional write-up | WRITE — arm64 guest-only, scarce boxes |
| Parallels or VMware Fusion | Mature on Apple Silicon | WRITE — paid |
| Nomad agents as Docker containers on the host | Lightest | WRITE — weaker isolation; Docker-in-Docker for the jobs |
| Three separate Lima VMs | Genuine node isolation | WRITE — RAM and disk budget on a 16 GB / tight-disk host |
| Three Nomad servers (raft quorum) | Survives a server loss | WRITE — one guest, OSS, 3-day exercise |

### Why

WRITE. Cite:

- Why a VM at all, given the jobs themselves are Docker.
- Why one VM rather than three, and what co-location actually loses.
- Whether "even if they sit on one host" is a concession you are leaning on, or is enough for
  what the exercise tests. Be honest.
- What the data/compute split buys: only `client-1` declares `pgdata` / `redisdata`; a probe job
  was filtered with `missing compatible host volumes` on the compute nodes.
- Why 2.0.4 over 1.10.5.

### What it costs

WRITE. Several of these are demonstrated, not hypothetical:

- One Nomad server is a single point of failure (scheduler + variables store).
- Four agents share one kernel, one Docker daemon, one page cache. Killing an agent is not losing
  a machine (gap G10).
- Capacity is hand-sliced: client-1 **4000 MHz / 2800 MB**, client-2/3 **4000 MHz / 1950 MB** each.
  They must sum to less than the VM. Drift from `infra/lima/nomad-cluster.yaml` is silent.
- arm64 fingerprints `cpu.totalcompute = 0`. Remove `cpu_total_compute` and the cluster looks
  healthy and schedules nothing.
- `client-1` is storage + ingress + observability. Losing it loses all three.
- Grafana 13 is a **1.79 GB** image. The first 128 MB reservation OOM-killed.

---

## ADR-003 — Nomad-native service discovery, no Consul

- **Status:** Accepted
- **Date:** 2026-08-21
- **Relates to:** acceptance S2, S3, P1.2, X4

### Context

The brief lets us pick Nomad native SD or Consul. Traefik v3 must use a provider, not a static
route file. Prometheus must discover scrape targets. No Consul agent exists in this cluster —
no `consul` block in the agent configs, no Consul process in the guest.

### Decision

Nomad-native SD only. Traefik: `--providers.nomad=true`, `watch=true`, `exposedByDefault=false`.
Prometheus: `nomad_sd_configs` against Nomad HTTP, keep-if-`metrics`. Services find each other
with `template` + `nomadService`. No Consul DNS.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Consul for SD + Traefik Consul Catalog | Extra agents on a VM that already runs four Nomad processes; Consul DNS and richer checks | WRITE |
| Consul + Consul Connect | mTLS, intentions; Enterprise-shaped operational cost on a local demo | WRITE |
| Static Traefik file provider | Routes would exist in git; `make validate-layout` already fails if a static route file appears | WRITE — say *why* the brief forbids it (silent drift / "discovered, not written"), not only that it does |

### Why

WRITE. Cite:

- What a Consul cluster would cost *at this size*, and what it would buy that we used.
- Which Consul features would matter at 100× (DNS, Connect, script checks) and whether any are
  needed for the demo.
- Addressing without Consul DNS: `{{ range nomadService "postgres" }}` in a `template` block.
  The migration job waits on that render, which also orders it behind Postgres.

> **A cost this choice imposed.** Nomad native SD supports only `tcp` and `http` checks. `script`
> is Consul-only. A TCP check on PostgreSQL passes while the server is still recovering. Query-level
> health is asserted by the migration job and `make platform-status` (gap G11). Put that in Cost,
> do not absorb it.

### What it costs

WRITE. Candidates:

- No DNS; every consumer needs a template render or a Traefik hop.
- No mesh, no mTLS, no intentions.
- Health checks are less expressive than Consul's. Postgres is the place that hurts.
- Moving to Consul later touches every jobspec.

---

## ADR-004 — Static host volumes for stateful workloads

- **Status:** Accepted
- **Date:** 2026-08-22
- **Relates to:** acceptance P1.3, P1.5, G6

### Context

Part 1.3 asks where Postgres data lives: host volume, CSI, dynamic host volume, or a reasoned
"it's ephemeral". Redis AOF and the Prometheus TSDB face the same question.

What shipped: static host volumes `pgdata` and `redisdata` declared only on `client-1`, claimed
by the Postgres and Redis jobs. `replaydata` is on every client (read-only) so the producer can
run on compute. Prometheus and Grafana are ephemeral; dashboards and scrape config are
provisioned from git (G6 closed).

### Decision

Static host volumes on `client-1` for Postgres and Redis. `migrate { max_parallel = 0 }` on both
jobs — there is nowhere else to go. Prometheus TSDB and Grafana SQLite are allocation-local and
disposable.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Dynamic host volumes (Nomad 1.10+) | Scheduler can create volumes; still node-local; more API surface | WRITE |
| CSI (`democratic-csi`, hostpath CSI) | Real answer at 100×; another plugin, another failure mode, another afternoon | WRITE — the brief says "host volume because X, CSI later because Y" scores higher than undocumented CSI |
| Fully ephemeral Postgres, reseeded on every deploy | `make demo` would lose batch jobs, fraud alerts, `ground_truth` (1,852,394 rows) | WRITE |
| `ephemeral_disk` sticky + migrate | Survives a reschedule *on the same node*; migrate cannot leave `client-1` anyway | WRITE |

### Why

WRITE. Cite:

- A row written to `batch_jobs` survived `nomad job stop -purge postgres` and a redeploy.
- The scheduler filtered compute nodes with `missing compatible host volumes`.
- Why ephemeral Prom/Grafana is acceptable here (live questions, not historical replay) and why
  adding a volume later is a new decision, not a silent edit.

### What it costs

WRITE. Candidates:

- Postgres can only run on `client-1`. Node death is data-layer death until it returns.
- Nomad will not reschedule these allocations elsewhere. A drain strands them.
- No snapshots, no backups.
- `PGDATA` had to be a *subdirectory* of the mount — the image refuses to init into a non-empty
  directory.

---

## ADR-005 — PostgreSQL as the batch job queue

- **Status:** Accepted
- **Date:** 2026-08-22
- **Relates to:** acceptance A2, A5, A6, A7, A8

### Context

Part 2 is one question five ways: how work is executed, where state lives, what happens when a
worker dies, whether `POST /jobs` is retry-safe, and what 50 concurrent 200k submissions do.
All of that is the queue.

What shipped: tables `batch_jobs`, `batch_chunks`, `batch_items`. A long-lived worker pool
(`count = 3`) claims with `FOR UPDATE SKIP LOCKED` under `BATCH_LEASE = 60s`. Results are keyed
by `(job_id, row_id)`. Admission is checked *before* the body is read: over `BATCH_MAX_ROWS`
(200,000) → 413; over `BATCH_MAX_QUEUE_ROWS` (500,000) → 429 + `Retry-After`.

### Decision

PostgreSQL is the queue. Workers are a Nomad service, not a parameterized batch job per chunk.
Lease expiry is the recovery. The unique index on `idempotency_key` is the retry mechanism.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Nomad parameterized batch job per chunk | Most Nomad-native; brief lists it first. 120k / 2000 = **60 chunks** → 60 Nomad jobs per submission | WRITE — scheduler overhead, and job/chunk/result state still needs a store |
| Redis as the work queue (broker already present) | Fast claims; state split across Redis and Postgres (results, status, idempotency) | WRITE |
| In-memory queue in the API process | Dies with the allocation; two API replicas would not share it | WRITE |
| One Nomad `batch` job per submission, `count` fan-out | Ties job lifetime to Nomad job lifetime; a worker death is a Nomad failure, not a lease reclaim | WRITE |

### Why

WRITE. Cite:

- Ingest of 120,000 rows: **202 in 1,960–2,474 ms**. Scoring is not on that path.
- Mean chunk time **0.363 s / 2,000 rows (~5,500 rows/s/worker)** over 300 chunks.
- Kill demo (`make demo`): SIGKILL at ~22k; stall at **118,000 / claimed=1** for ~60 s; finish
  **120,000 = 120,000 distinct, 0 unscored**. Survivor log: `chunk reclaimed after a previous attempt`.
- Same `Idempotency-Key` → original job id, HTTP 200. Unique index is the mechanism.
- 429 demo: five 120k accepts built the queue to 600,000; sixth was 429; depth unchanged
  (body never ingested). `/healthz` stayed 200.

### What it costs

WRITE. Candidates:

- Every claim is a write transaction. Postgres is the throughput ceiling.
- SKIP LOCKED polling wakes workers with nothing to do.
- Recovery latency **equals the lease (60 s)** — measured, not theoretical. A shorter lease
  recovers faster and false-kills a slow worker.
- Duplicate work happens (chunk 46 ran twice). The primary key is what makes that safe.

---

## ADR-006 — Redis Streams as the event broker

- **Status:** Accepted
- **Date:** 2026-08-22
- **Relates to:** acceptance S5, P1.5, B1, B4, B6

### Context

The brief offers Redis Streams, NATS JetStream, or Kafka/Redpanda. Workload: 1.85M synthetic
transactions, replay at `wall` / `Nx` / `max`, lag as a first-class number, scale 1→3→1.

What shipped: Redis **8.6.5**, AOF `everysec`, `maxmemory-policy noeviction`. One stream
`transactions`, one group `fraud-scorers`, consumer name `fraud-<alloc[:8]>`. `XREADGROUP`,
`XACK` after commit, `XAUTOCLAIM` every 10s / 60s min-idle. Replay reset is `XTRIM MAXLEN 0`,
not `DEL`.

### Decision

Redis Streams. One stream, one group. Lag is Redis's own `XINFO GROUPS` lag, exported as
`fraud_consumer_lag_entries`. Event-time lag (`now − unix_time`) is a second gauge — its
*shape* during replay is what matters; the absolute value against 2019–2020 data is years.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Kafka / Redpanda | Partitions, consumer groups, a real log; another cluster on the same 8 GiB VM | WRITE |
| NATS JetStream | Native ack, redelivery, lag; was the old plan's default; another image and another operational story next to Redis | WRITE |
| Postgres `LISTEN`/`NOTIFY` or a second queue table | One store; notify is not a backlog, and polling Postgres for 1.85M events competes with the batch queue | WRITE |
| Redis Pub/Sub (no streams) | No backlog, no ack, no consumer group, no lag | WRITE |

### Why

WRITE. Cite:

- Scale 1→3→1: deployments `1796301d`, `4c05ecf3`, `86de1d29` all successful. At count=3:
  `entries-read=150000`, `lag=0`, `pending=0`. After scale-down: **100,000 = 100,000** distinct.
- `make demo` scene 4: consumers at 0, **XLEN=20000 processed=0**, then drain to 20,000 distinct.
- `DEL` of the stream key deletes the group. Running consumers then sit in a `NOGROUP` loop.
  That is why reset is `XTRIM`.
- `noeviction`: a full stream refuses writes instead of dropping unconsumed entries.

### What it costs

WRITE. Candidates:

- No partitions. Do not depend on global order — say so, and that scoring a transaction does
  not need the previous one.
- Retention is memory-bound. A `MAXLEN` trim can drop unread entries. Reset uses `MAXLEN 0`
  deliberately; a production trim policy does not exist.
- AOF `everysec` is not a replicated log. Redis loss loses un-acked events.
- Pending-entries grow if `XAUTOCLAIM` is not running. It lives *in* the consumer, so a total
  consumer outage does not reclaim anything until one returns.

---

## ADR-007 — At-least-once delivery plus database deduplication

- **Status:** Accepted
- **Date:** 2026-08-23
- **Relates to:** acceptance B3, B4, B5, A6

### Context

Part 3: state the delivery semantics and how you would know if they were violated. The dataset
gives `trans_num` as a real unique key.

What shipped: at-least-once. `INSERT ... ON CONFLICT (trans_num) DO NOTHING`. `XACK` only after
that commit. Invariant: `count(*) = count(DISTINCT trans_num)` on `processed_transactions`.
Metric: `fraud_duplicates_suppressed_total`. Unit test: persist error ⇒ ack is not called.

### Decision

At-least-once plus database dedup on `trans_num`. The conflict clause is the safety mechanism.
The drain and `XAUTOCLAIM` are latency, not correctness.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| At-most-once (ack before processing) | Crash after ack loses the event; the brief asks how we'd know we lost one | WRITE |
| Effectively-once via outbox / two-phase | Would couple Redis and Postgres in one transaction we do not have | WRITE |
| Dedup in process memory (LRU) | Dies with the allocation; two consumers would both "see first" | WRITE |
| Dedup in Redis (`SET NX`) | Fast; then results in Postgres and dedup in Redis can diverge | WRITE |

### Why

WRITE. Cite:

- `XGROUP SETID … 0` re-delivered 50k. `fraud_duplicates_suppressed_total` rose to **25,000**
  on one replica; table stayed **50,000 = 50,000**.
- Same invariant after scale, rollout, SIGKILL, and `make demo` scenes 4 and 5 (20k then 30k).
- Reverse the ack order and a crash after ack / before persist drops the event *and* the
  redelivery. That is the one-sentence failure mode.

### What it costs

WRITE. Candidates:

- Every event is a database round trip. Consumer RSS is 3–8 MiB; the ceiling is Postgres, not
  the model.
- `processed_transactions` grows with the dataset. No retention job exists.
- Metrics and log lines are *not* idempotent. Name that "effectively once" covers the row, not
  the side effects.
- A schema mistake on `trans_num` becomes a silent double-write. The demo query is what makes
  that visible.

---

## ADR-008 — Model artifacts baked into images

- **Status:** Accepted
- **Date:** 2026-08-23
- **Relates to:** acceptance A1, X1, I5

### Context

Cross-cutting: how the model reaches an allocation, and how a new one ships. Serving in Go makes
"swap the file" a different problem than it is in Python.

What shipped: JSON artifacts committed under `ml/artifacts/` (`agnews.json` **5.6 MB**,
`fraud.json` small), copied into images at `make build`. Image tag is a hash of services +
`go.mod` + both artifacts. `model_info{version=…}` is the artifact content hash. A new model
is a new image and a rolling deploy. X1 (showing that metric change live) is still outstanding.

### Decision

Bake the JSON into the image. Deliberately require a rebuild to ship a model. Datasets stay
git-ignored; artifacts do not.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Nomad `artifact` from MinIO/S3 | Hot-swap without rebuild; another service, credentials, and a "which object did we load?" story | WRITE |
| Shared host volume, read-only mount | Works on this VM; on separate machines it is object storage. Also lets allocs silently load different files if the volume is updated mid-flight | WRITE |
| Nomad variables holding the artifact | `agnews.json` is 5.6 MB; variables are for secrets, not models | WRITE |
| Hot reload in-process | No restart; two replicas can run two models during a copy; parity test no longer describes production | WRITE |

### Why

WRITE. Cite:

- Why an immutable image+model pair is worth losing hot-swap (reproducibility, one rollback
  unit, parity fixture = what serves).
- Why committing 5.6 MB of JSON is acceptable when committing `data/` is not (I4 vs I5).
- Vocabulary capped at 50k features — a serving-driven bound, not a tuning exercise.

### What it costs

WRITE. Candidates:

- A data scientist cannot ship a model. `make build && make deploy` is the path.
- Rolling a model and rolling code are the same operation. A model rollback drags code.
- The blob lives in git forever.
- X1 is still unproven in a transcript: the metric exists, the "it changed without dropped
  requests" demo does not.

---

## ADR-009 — Graceful consumer rollout

- **Status:** Accepted
- **Date:** 2026-08-24
- **Relates to:** acceptance B4, B5, B6, X6

### Context

Part 3 calls this the interesting one. Nomad's default update assumes drainable connections. A
stream consumer holds claimed-but-unacked entries. "Container started" is not "safe to replace."

What shipped: `kill_signal=SIGTERM`, `kill_timeout=45s` (drain budget 20s + HTTP grace).
`update { max_parallel=1, health_check="checks", min_healthy_time="15s", auto_revert=true }`.
On SIGTERM the consumer stops `>`, finishes pending (`0`), exits. `XAUTOCLAIM` is the
backstop. `SERVICE_VERSION` is a Nomad variable so a rollout does not require editing scoring.

### Decision

Build the drain in the process. Size `kill_timeout` above it. Replace one allocation at a time,
and only after `/readyz` (Postgres + Redis + a real `Score` call) has been healthy for 15s.
Correctness is ack-after-commit (ADR-007), not the drain.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Nomad default rolling update | `task_states` healthy the instant the container starts; next alloc is killed while the old one still holds pending | WRITE |
| Canary + `auto_revert` (as on batch-api) | A canary *joins the group and takes real entries*. It is not an isolated test | WRITE — this is in the jobspec comment; put it in your words |
| Blue/green: second consumer group, then cut over | Two groups double-process unless the cutover is perfect; we already dedup, so it "works" by wasting work | WRITE |
| Stop everything, deploy, restart | Honest; lag becomes the whole backlog; fails "rolling" | WRITE |

### Why

WRITE. Cite:

- Default failure mode in one sentence: Nomad kills a consumer that still owns pending entries.
- `/readyz` does **not** require a recent read. An idle stream is valid; lag is how you see it.
  `min_healthy_time=15s` is "joined and can score", not "claimed work".
- Zero lost events is *measured*: `count(*) = count(DISTINCT trans_num)` across the cutover.
- First rollout: `SERVICE_VERSION=v2`, deployment `7caa1df4`, 100,000 = 100,000.
- `make demo` scene 5: `service_version=demo-1787466992`, deployment `b93fbeea` successful,
  30,000 = 30,000, `POST /fraud/score` → 0.093 after the new allocs.
- SIGKILL at max rate often sees `pending=0` (200-event batch commits in tens of ms). Say that
  honestly. The drain is a latency optimisation.

### What it costs

WRITE. Candidates:

- `kill_timeout=45s` makes every deploy wait, and delays killing a genuinely stuck process.
- `max_parallel=1` makes rollout time linear in consumer count.
- Lag spikes during replacement. Quantify from a replay if you have the number; if you only
  have "successful + invariant held", say you did not measure the spike.
- OOM or SIGKILL bypasses SIGTERM. Worst case: pending sits until `FRAUD_CLAIM_MIN_IDLE=60s`,
  then `XAUTOCLAIM`. Duplicate work, then the primary key.
- Batch-api canary + a request generator (zero non-2xx) is still not built (X6 half). This
  record covers the consumer. Do not claim the API half.
