# Execution Plan — Nomad Platform + Two ML Services (3-Day, Agent-Assisted)

> ## ⚠️ Superseded in part — read this first
>
> This was the **pre-implementation** plan. It is kept because its reasoning about *why* each decision
> matters is still the best summary in the repository, and because a plan that was revised is more
> honest than one quietly rewritten to match the outcome.
>
> Where this document and the shipped system disagree, the shipped system wins. The authoritative
> sources are [`ADRs.md`](../ADRs.md), [`docs/acceptance.md`](acceptance.md),
> [`docs/architecture.md`](architecture.md) and [`docs/assumptions.md`](assumptions.md).
>
> ### Decisions that changed, and why
>
> | This plan said | What shipped | Why it changed |
> |---|---|---|
> | **NATS JetStream** as the broker (§1 Decision 2) | **Redis Streams** | Chosen for a smaller operational surface; the lag story is more DIY, which ADR-006 has to own. JetStream's `num_pending` would genuinely have been easier. |
> | **docker-compose or Vagrant**, 4 nodes (§0, §3.2) | **One Lima VM**, 4 Nomad agents as systemd services | The dev host is an Apple M1 Pro with <10 GB free disk. Four VMs did not fit, and Vagrant has no good open-source provider on Apple Silicon. The brief permits 3 clients "even if they sit on one host". |
> | **Migrations as `prestart` tasks** (§4.2, ADR 8) | **A `db-migrate` batch job** | A prestart task runs once *per allocation*, so three batch workers would migrate three times concurrently on every deploy. Once per deployment is what "part of deployment" means. |
> | `pgdata` on **client-3** (§1 Decision 4) | `pgdata` + `redisdata` on **client-1** (`node_class = data`) | Cosmetic; the data node is client-1 and carries ingress and observability too. |
> | Repo layout `jobs/`, `migrations/`, `ml/`, `cluster/` (§2) | `infra/jobs/`, `db/migrations/`, `ml/artifacts/`, `infra/lima/` | Settled in the scaffold commit. |
> | Nomad version unstated | **2.0.4** | 1.10.5 is the *last community release* of the 1.10 line; 1.10.6→1.10.14 are Enterprise-only. 2.0.0 is a renumbering milestone with no breaking changes. |
> | Model artifact via **`artifact` stanza from object storage** (§6.5) | Still open — ADR-008 leans to baking into the image | Not yet built. Decide when the services exist. |
>
> ### What this plan got right and still governs
>
> Go with JSON coefficients over ONNX; the parity fixture as the highest-value test; Nomad native SD
> over Consul; a worker pool draining a Postgres chunk queue over Nomad dispatch; at-least-once plus an
> idempotent sink; and the §8 critical-cases checklist, which remains the best list of things to prove.

This is a working plan you can follow step by step, structured so your **commit history, ADRs, and demo** tell the evaluators exactly what they said they're scoring: architecture, failure handling, rollouts, and reasoning — not code volume.

---

## 0. The 30-second outline

```
Day 0 (2–3 hrs, evening before if possible)
  └── Decisions locked, repo skeleton, ADR stubs, cluster boots

Day 1 — The Platform
  ├── 3-client Nomad cluster (docker-compose or Vagrant), one command
  ├── Traefik v3 via Nomad-native SD
  ├── Postgres as a Nomad job + host volume + migrations-on-deploy
  └── Broker (NATS JetStream) as a Nomad job
  ✅ Milestone: `make up` → whoami test service routable through Traefik

Day 2 — Service A (batch-scorer)
  ├── make train (TF-IDF + LogReg, ~30 min, then STOP touching ML)
  ├── Job state machine in Postgres (jobs + chunks tables)
  ├── API service + worker pool (SKIP LOCKED chunk claiming)
  └── Demo: kill worker mid-job, job still completes
  ✅ Milestone: 120k rows scored end-to-end, retry-safe POST

Day 3 — Service B (fraud-scorer) + polish
  ├── Producer (replay clock, label held out), consumer with dedup
  ├── Sync scoring endpoint sharing the model
  ├── Rolling deploy demo (zero lost events), lag dashboard
  └── Writing: ADRs, AGENTS.md, architecture.md, DEMO.md, README Qs
  ✅ Milestone: full demo recorded / scripted
```

**Golden rule for the timebox:** every half-day ends with something that *runs* and a commit that says so. If a component is fighting you at the 90-minute mark, write the ADR for the fallback and move on — the brief explicitly rewards this.

---

## 1. Lock the decisions first (with the tradeoffs you'll defend)

These five choices shape everything downstream. Decide them before writing any code, and write the ADR stub the moment you decide — the ADRs are "the single highest-weighted artifact."

### Decision 1 — Language: **Go** (recommended), with the JSON-coefficients approach

| Option | Pros | Cons / cost |
|---|---|---|
| **Go** ✅ | Single static binary → tiny images, fast Nomad deploys; goroutines make the Part 2 fan-out and Part 3 consumer natural; resource stanzas are honest (a Go worker at 128MB is real) | Model must cross the language boundary — solved below |
| Python | Zero model-boundary problem; fastest to write | Process-pool concurrency is clunkier to size in Nomad; fat images; the GIL story becomes an interview question you don't need |
| Rust | Same ops benefits as Go | `ort` native linking in containers is the one thing the brief warns "agents don't rescue you from" — real risk of losing an afternoon |

**Model boundary:** dump coefficients + vocabulary to JSON at train time, implement the forward pass in Go (~30 lines: sparse dot product + sigmoid/softmax). The brief literally says "we will say so out loud if you pick it." Take the free points.
- **Tradeoff to state in the ADR:** you're reimplementing scikit-learn's TF-IDF transform (tokenization + idf weights + L2 norm), so you must **verify parity** — export 100 test rows with sklearn's predictions and assert your Go implementation matches within 1e-6. Commit that parity test; it's exactly the "you own every line" evidence they want.
- **What ONNX would have bought you:** model-family flexibility (swap in anything sklearn exports). You don't need it for a fixed logistic regression. Say that.

> Acceptable alternative: **Python for both services** if Go isn't a language you can defend in an interview. Everything in this plan still works — swap goroutine pool → `multiprocessing` pool, and note in the ADR that you sized allocations per-process.

### Decision 2 — Broker: **NATS JetStream** (recommended)

| Option | Pros | Cons |
|---|---|---|
| **NATS JetStream** ✅ | Single ~20MB binary, trivial as a Nomad job; durable pull consumers give you explicit ack, redelivery, and **lag as a first-class API number** (`num_pending`); scaling consumers 1→3→1 is just more pullers on one durable | Fewer people know it than Kafka — fine, that's what the ADR is for |
| Redis Streams | Simplest mental model; XAUTOCLAIM handles dead consumers | Consumer-group lag is more DIY (XINFO + arithmetic); persistence story (AOF) needs an explicit ADR paragraph |
| Kafka/Redpanda | The "real world" answer at scale | Heaviest thing in your cluster by far; partition management eats your Day 3; you'd be running one broker anyway, so its benefits don't show |

**Why JetStream wins for this brief specifically:** Part 3's hard requirements are ack semantics, redelivery on consumer death, observable lag, and clean scale up/down — JetStream hands you all four natively, so your code demonstrates *your* delivery-semantics reasoning instead of broker plumbing.

### Decision 3 — Service discovery: **Nomad native SD** (no Consul)

- **Pro:** one fewer distributed system to run, upgrade, and debug on 3 nodes. Traefik v3 has a first-class Nomad provider (`--providers.nomad`), and Nomad 1.10+ native SD covers registration + health checks.
- **Con (state it):** no service mesh, no cross-cluster SD, template re-rendering on service churn is coarser than Consul's. At real scale with dozens of services you'd revisit.
- This is a *fewer-moving-parts* decision — exactly the axis they said scores better in an agent-assisted round.

### Decision 4 — Postgres data: **static host volume, pinned to one client node**

- Declare `host_volume "pgdata"` on client-3's config; the Postgres job uses `volume` + a `constraint` pinning it there.
- **Pro:** data survives allocation restarts and job redeploys; dead simple; honest about what 3 co-located "nodes" can offer.
- **Con (the ADR's "what it costs you"):** the node is now a pet — if client-3 dies, Postgres is down until it returns. No failover.
- **The "real version" paragraph:** CSI volume (EBS/Ceph) so Postgres can reschedule anywhere, or managed Postgres, or Patroni for actual HA. *Describe, don't build* — the brief says so.

### Decision 5 — Batch execution model: **long-lived worker pool draining a Postgres-backed chunk queue**

| Option | Pros | Cons |
|---|---|---|
| **Worker pool + Postgres queue** ✅ | Job state, chunk state, and results all live in one place (Postgres) with transactional claims (`FOR UPDATE SKIP LOCKED`); worker death → lease expiry → automatic reclaim, which makes your kill-a-worker demo *boring in the good way*; backpressure is just "chunks queue up" | You wrote a queue; must implement lease/heartbeat correctly |
| Nomad dispatch (parameterized batch job per chunk) | Very "Nomad-native"; showcases the scheduler | 50 concurrent 200k-row submissions → thousands of dispatched allocs hammering the scheduler; job state still needs a DB anyway; result assembly is harder |
| Push chunks to JetStream, workers consume | Reuses the broker | Now batch job state is split across broker + DB; results/status queries get awkward |

**Why the pool wins:** the brief's four probes for Part 2 (execution, state-on-death, retry-safety, backpressure) all get one-sentence answers when everything is rows in Postgres. Mention dispatch as the alternative and *why* you rejected it (scheduler pressure under the 50-concurrent-submissions scenario) — that's a complete ADR.

---

## 2. Repo layout and commit discipline

```
.
├── Makefile                  # up / down / data / train / deploy / demo-* targets
├── README.md                 # bring-up + demo + the two questions
├── ADRs.md                   # 8 records, written by hand, as you go
├── AGENTS.md                 # agent-wrong-turn log, as you go
├── docs/architecture.md      # one Mermaid diagram + a page of prose
├── DEMO.md                   # commands + expected output
├── cluster/                  # docker-compose.yml (nomad server + 3 clients), nomad configs
├── jobs/                     # *.nomad.hcl: traefik, postgres, nats, batch-api, batch-worker, fraud-scorer, producer
├── migrations/               # 001_..., 002_... (golang-migrate)
├── ml/                       # train_agnews.py, train_fraud.py, export_json.py, parity fixtures
├── services/
│   ├── batch-scorer/         # api/ + worker/ (one Go module, two binaries)
│   └── fraud-scorer/
└── producer/                 # replay producer (Python is fine here — it's a load tool)
```

**Commit strategy (they said "real commit history" — treat it as a graded artifact):**
- Commit at each working milestone, not each file. 25–40 commits over 3 days is a healthy shape.
- Message format: `part1: traefik via nomad provider — routes discovered from service tags`. The message says *what works now*.
- When you override the agent, make it its own commit: `fix: agent used traefik v2 tag syntax; v3 requires ...` — then copy that line into AGENTS.md. Your AGENTS.md writes itself and is verifiable against history.
- Commit ADR entries in the same commit as the decision they record. An ADR dated with the code it describes is credible; ten ADRs in one final commit reads as post-hoc.
- Never commit: datasets (Makefile target), model artifacts if large (or commit the small JSON coefficients — they're a few hundred KB, committing them is defensible and makes bring-up hermetic; say so in the ADR), secrets (Nomad variables, seeded by a bootstrap script).

---

## 3. Day 0 — Setup (2–3 hours)

**Goal: cluster boots; decisions written down.**

1. `git init`, commit the skeleton above with empty stubs. First commit = repo structure + Makefile targets that echo "not implemented".
2. **Cluster:** docker-compose with 4 containers — 1 Nomad server (also runs the scheduler UI), 3 Nomad clients (privileged, with the docker socket mounted so clients can run Docker driver tasks, distinct `node_class`/meta so constraints mean something). Alternative: Vagrant with 4 VMs — heavier, more "real"; docker-compose is fine and faster, note the tradeoff in an ADR footnote.
3. Client 3's config declares the `pgdata` host volume. Give each client a `meta.role` (e.g., `infra`, `worker`, `worker`) so you have something to constrain on.
4. `make up` → `nomad node status` shows 3 ready clients. **Commit: "cluster: 3-client nomad on compose, one-command bring-up".**
5. Write ADR-001 (language), ADR-002 (broker), ADR-003 (SD), ADR-004 (pg storage), ADR-005 (batch model) as *stubs with the decision line filled in*. You'll flesh in "what it costs" as you hit the costs.

**Agent-verification checkpoint (this is where agents fail loudly):** ask the agent for the cluster configs, then verify against `nomad agent -dev` docs yourself — invented config keys in client HCL are a classic. First AGENTS.md entry usually comes from here.

---

## 4. Day 1 — The platform (Part 1)

### 4.1 Traefik (morning)

- Nomad system job (or service job constrained to one node with a static port 80/8080).
- Config: `--providers.nomad.endpoint.address=http://<server>:4646`, entrypoint `web :80`, dashboard on for the demo.
- Routing comes from **service tags** on each app job:
  ```hcl
  service {
    name     = "batch-api"
    port     = "http"
    provider = "nomad"
    tags = [
      "traefik.enable=true",
      "traefik.http.routers.batch.rule=Host(`batch.localhost`)",
    ]
    check { type = "http" path = "/health" interval = "10s" timeout = "2s" }
  }
  ```
- **Prove it before moving on:** deploy `traefik/whoami` with tags, `curl -H 'Host: whoami.localhost' localhost`, then delete the whoami job. Commit.
- ⚠️ **Known agent traps here (check every one, harvest for AGENTS.md):** v2-style tag syntax (`traefik.frontend.*`), Consul provider config when you're using Nomad provider, `to = 80` vs `static = 80` port confusion, missing `provider = "nomad"` in the service block (defaults can differ by Nomad version).

### 4.2 Postgres + migrations (midday)

- Nomad job, docker driver, `volume "pgdata"`, constraint to client-3.
- **Secrets:** `nomad var put nomad/jobs/postgres db_password=...` (from a gitignored bootstrap script or interactive prompt), then in the jobspec:
  ```hcl
  template {
    data        = "POSTGRES_PASSWORD={{ with nomadVar \"nomad/jobs/postgres\" }}{{ .db_password }}{{ end }}"
    destination = "secrets/env"
    env         = true
  }
  ```
- **Migrations as part of deployment, not a manual step:** a `migrate` **prestart task in the same task group** as each service that needs the schema (or a dedicated migration group in the Postgres job). Use `golang-migrate` image, `lifecycle { hook = "prestart" }`. Migrations are idempotent and versioned, so every deploy re-asserts the schema. State the alternative you rejected (separate batch job you must remember to run — exactly the "manual step" the brief forbids).
- Verify: kill the Postgres allocation (`nomad alloc stop`), it reschedules **on the same node**, data intact. That's a demo beat — script it now.

### 4.3 NATS JetStream (afternoon)

- Nomad job, `nats:alpine` with `-js` and a file-backed store dir (host volume or ephemeral disk + `sticky = true`; ADR the choice — ephemeral+sticky is defensible for the exercise, say what it costs: broker node loss loses the stream).
- Create the stream + durable consumer declaratively at deploy time (an init/prestart task running `nats stream add ... --config`), not by hand.
  - Stream `TX`, subject `tx.events`, file storage, `MaxAge` a few days.
  - Durable pull consumer `fraud-scorer`, `AckExplicit`, `AckWait=30s`, `MaxDeliver=5`, DLQ-ish: after MaxDeliver, messages surface via advisory subject — note it, don't build it.
- Verify with `nats bench` or a 10-line publish script. Commit.

**End of Day 1 milestone commit:** `make up && make deploy-platform` from clean checkout → Traefik dashboard shows Postgres health, NATS up, whoami routed. If anything here is flaky, fix it *now* — everything after depends on it.

---

## 5. Day 2 — Service A: batch-scorer (Part 2)

### 5.1 Training + export (first hour, hard stop)

- `make train-agnews`: sklearn `TfidfVectorizer(max_features=50000, ngram_range=(1,1)) + LogisticRegression(multi_class='multinomial')`. No tuning — the brief threatens you if you tune.
- `export_json.py` → `agnews_model.json`: `{vocab: {token: idx}, idf: [...], coef: [[4 x V]], intercept: [...], classes: [...]}`.
- **Parity fixture:** dump 200 test rows + sklearn's predicted class & probabilities to `ml/fixtures/agnews_parity.json`. Your Go test asserts match. *This one test is worth more than any other test in the repo.*
- Go inference: lowercase + sklearn's default token pattern `(?u)\b\w\w+\b`, tf → idf multiply → L2 normalize → W·x + b → argmax. ~80 lines with the tokenizer. Gotchas the parity test will catch: sklearn's `sublinear_tf=False` default, l2 norm, idf smoothing formula `ln((1+n)/(1+df))+1`.

### 5.2 Schema (the heart of the design)

```sql
CREATE TABLE jobs (
  id              uuid PRIMARY KEY,
  idempotency_key text UNIQUE,            -- retry safety
  status          text NOT NULL,          -- queued|running|done|failed
  total_rows      int, completed_rows int DEFAULT 0,
  created_at      timestamptz DEFAULT now()
);
CREATE TABLE chunks (
  job_id     uuid REFERENCES jobs,
  chunk_no   int,
  status     text NOT NULL DEFAULT 'pending',   -- pending|leased|done|failed
  payload    jsonb,                             -- the rows (or an offset range into stored input)
  lease_expires_at timestamptz,
  attempts   int DEFAULT 0,
  PRIMARY KEY (job_id, chunk_no)
);
CREATE TABLE results (
  job_id uuid, chunk_no int, row_no int, label text, confidence real,
  PRIMARY KEY (job_id, chunk_no, row_no)
);
```

### 5.3 API service (`batch-api`)

- `POST /jobs`: read body → **honor `Idempotency-Key` header (fallback: sha256 of body)** → `INSERT ... ON CONFLICT (idempotency_key) DO NOTHING RETURNING id`; on conflict, return the existing job id with `200` instead of `202`. That's your retry story, and it's demonstrably correct.
- Split into chunks of ~2,000 rows in the same transaction, mark job `queued`, **return immediately**. 120k rows = 60 chunks.
- `GET /jobs/{id}`: one aggregate query over chunks → status + partial counts.
- `GET /jobs/{id}/results`: stream rows (order by chunk_no, row_no); paginate or stream NDJSON so 120k results don't need a 100MB buffer.
- **Backpressure (the 50-concurrent-submissions probe):** (a) cap request body size, (b) `429` when `SELECT count(*) FROM chunks WHERE status='pending'` exceeds a threshold — queue depth *is* the backpressure signal, (c) workers are a fixed pool so the database is the only thing absorbing burst, and it's the component built for it. Write these three sentences into the ADR.

### 5.4 Worker (`batch-worker`)

Core loop — this is the piece to be able to whiteboard cold:

```sql
UPDATE chunks SET status='leased', lease_expires_at=now()+interval '60s', attempts=attempts+1
WHERE (job_id, chunk_no) IN (
  SELECT job_id, chunk_no FROM chunks
  WHERE status='pending' OR (status='leased' AND lease_expires_at < now())
  ORDER BY job_id, chunk_no
  FOR UPDATE SKIP LOCKED LIMIT 1
) RETURNING *;
```

- Score the chunk in-process (goroutines across rows), write results + `status='done'` + bump `jobs.completed_rows` **in one transaction**. Worker dies mid-chunk → lease expires → another worker reclaims. Because the result write and the done-mark are atomic, a reclaimed chunk simply overwrites — results table PK makes re-scoring idempotent.
- `attempts >= 5` → chunk `failed` → job `failed` with partial counts still visible.
- Nomad job: `count = 3`, spread across clients, resources sized from a real measurement (`nomad alloc status` under load — put the number in the ADR; "copied from a tutorial" is called out in the brief).
- **Demo script `make demo-kill-worker`:** submit 120k rows → `nomad alloc stop <worker>` → watch `GET /jobs/{id}` stall then resume → job completes with exactly 120,000 results. Assert the count in the script.

**End of Day 2 commit:** full Part 2 demo green.

---

## 6. Day 3 — Service B: fraud-scorer (Part 3) + writing

### 6.1 Training (30 min, hard stop)

- Features: `amt` (log1p), one-hot `category` (~14 values), `city_pop` (log1p), haversine(cardholder, merchant). StandardScaler + LogisticRegression(`class_weight='balanced'` is fine; do NOT resample — the brief forbids it).
- Export scaler means/stds + category vocab + coefficients to `fraud_model.json`. Same parity-fixture trick.
- Threshold: pick from precision-recall on the train split (e.g., precision ≥ 0.5), *one line* in the ADR on why — alerting usefulness under imbalance, not accuracy.

### 6.2 Producer (Python, ~100 lines)

- Reads dataset in `unix_time` order, strips `is_fraud`, publishes to `tx.events` with `Nats-Msg-Id: <trans_num>` header (JetStream server-side dedup window — free idempotency on the *publish* side).
- `--speed {1,100,max}` replay clock; `--limit N` for demos.
- **Ground truth:** `make load-labels` bulk-copies `(trans_num, is_fraud)` into a `labels` table in Postgres. Post-hoc comparison is then one SQL join — document that query in the README observability section. (ADR: alternative was embedding the label encrypted/hashed in the payload — rejected, leaks into the consumer's blast radius.)

### 6.3 Consumer

- Pull-subscribes on durable `fraud-scorer`, batch fetch (e.g., 100), score, and for flagged tx: `INSERT INTO flagged_transactions ... ON CONFLICT (trans_num) DO NOTHING`, **then ack**.
- **Delivery semantics, stated precisely (they asked you to state it):** *at-least-once from JetStream (ack-after-write), made effectively-once at the Postgres boundary by the unique key on `trans_num`.* How you'd know if it were violated: `SELECT trans_num, count(*) ... HAVING count(*) > 1` returns rows, or processed-count > stream-count. Put both queries in the README.
- Track *all* scored tx counts (a `scored_offsets`-style counter or a metrics counter) so lag + throughput are computable even when almost nothing is flagged — the imbalance point.
- Scale 1→3→1: multiple pullers on one durable consumer share work automatically; on scale-down, unacked messages redeliver after `AckWait`. Demonstrate with `nomad job scale`.
- **HTTP endpoints:** `/health` (checks NATS connected AND Postgres reachable AND model loaded — a meaningful health check, since they warned about `return 200`), `/metrics` (Prometheus: `consumer_lag`, `tx_scored_total`, `tx_flagged_total`, `scoring_latency`), and `POST /score` for synchronous single-transaction scoring, registered with Traefik tags. Same binary, same in-memory model → "sharing the model with the consumer" is literally true.
- `consumer_lag`: poll `ConsumerInfo.NumPending` every few seconds, export as a gauge. First-class number: it's on the dashboard and in the demo.

### 6.4 Rolling deploy of a stateful consumer (the "interesting one")

This is the section they flagged. The design:

- `update { max_parallel = 1  min_healthy_time = "10s"  auto_revert = true }` with `count = 2+`.
- **Graceful shutdown is the actual work:** on SIGINT/SIGTERM, stop fetching, finish + ack in-flight batch, close NATS connection, then exit. Set `kill_timeout = "30s"` ≥ your drain time.
- Because acks are per-message and unacked messages redeliver, even a *botched* drain loses nothing — it just re-scores, and the Postgres unique key absorbs it. **Say this sentence in the ADR and the interview**: correctness comes from ack semantics + idempotent sink; the graceful drain is a latency optimization, not the correctness mechanism.
- **Demo `make demo-rollout`:** producer at 100× → deploy v2 (bump a version label / trivially changed threshold) → show: lag rises briefly, no gap in `tx_scored_total`, post-run dedup query returns zero rows, `nomad deployment status` shows healthy canary progression.

### 6.5 Observability + writing (afternoon)

- Prometheus as a Nomad job scraping via Nomad SD; Grafana **optional** — a `docs/queries.md` with 6 documented PromQL/SQL queries (healthy? lag? batch throughput? flagged rate vs ground truth?) fully satisfies the brief and costs an hour less. If time remains, one Grafana dashboard JSON committed to the repo.
- **Model artifact distribution ADR:** coefficients JSON fetched via `artifact` stanza from a versioned URL (a MinIO job or even a static file server job), so a new model = new artifact URL = `nomad job run` with one variable changed — a redeploy but not a rebuild. State the alternative (bake into image: simplest, but couples model release to image release) and that for the Go binary a hot-swap endpoint would be the next step, deliberately not built.
- Finish `ADRs.md` (target: 8), `AGENTS.md` (3–5 entries harvested from your fix commits), `docs/architecture.md` (one Mermaid diagram: Traefik → services → Postgres/NATS, with the worker pool and producer), `DEMO.md`, record the walkthrough (asciinema is fastest — script it from DEMO.md).

---

## 7. The 8 ADRs to write (each: decision / alternatives / why / cost)

1. Go + JSON coefficients over ONNX/sidecar — cost: parity burden, single-model-family lock-in.
2. NATS JetStream over Redis Streams / Kafka — cost: team familiarity, no partition-level ordering story at scale.
3. Nomad native SD over Consul — cost: no mesh, coarser templating.
4. Postgres on a pinned host volume — cost: node is a pet, no failover.
5. Worker pool + Postgres chunk queue over Nomad dispatch — cost: hand-rolled lease logic; dispatch would showcase the scheduler better.
6. Idempotency via key + `ON CONFLICT` at both boundaries — cost: relies on client sending the key (hash fallback) and on the unique index (dedup scope = table retention).
7. At-least-once + idempotent sink over exactly-once machinery — cost: duplicate *work* under redelivery, absorbed at the DB.
8. Migrations as prestart tasks — cost: every deploy touches the schema path; a bad migration blocks the deploy (which is arguably the point).

(If you want a 9th: compose-based cluster over VMs — fidelity tradeoff.)

---

## 8. Critical cases checklist (test or explicitly ADR each)

- [ ] `POST /jobs` retried with same key → same job id, no double rows
- [ ] Worker killed mid-chunk → chunk reclaimed after lease expiry, results exact
- [ ] *All* workers killed → job resumes when workers return (state outlives compute)
- [ ] Postgres allocation restarted → data intact, services reconnect (verify your DB pool retries!)
- [ ] NATS restarted → consumer reconnects and resumes from durable position
- [ ] Duplicate publish of same `trans_num` → one row (both dedup layers)
- [ ] Consumer scaled 3→1 mid-stream → in-flight messages redelivered, none lost
- [ ] 50 concurrent submissions → 429s begin at threshold, nothing crashes, earlier jobs still finish
- [ ] Poison message (malformed JSON) → MaxDeliver exhausts, counted in a metric, doesn't wedge the consumer
- [ ] `/health` goes red when Postgres or NATS is actually down (prove it once)
- [ ] Rolling deploy at 100× replay → zero-loss evidence (count + dedup queries)

## 9. Extensions that add weight (only if genuinely ahead of schedule — in order of value-per-hour)

1. **Chaos target:** `make chaos` that kills a random worker every 30s during the batch demo — turns your failure handling into a headline.
2. **Job cancellation** (`DELETE /jobs/{id}`): shows you thought about lease-holders discovering cancellation.
3. **Model version label** flowing into results rows + metrics → enables "which model scored this" and shadow comparisons; one column + one label.
4. **Grafana dashboard JSON** if you did queries-only.
5. **DLQ consumer** that parks MaxDeliver-exhausted messages into a Postgres table.
6. **`spread`/`affinity` stanzas** with a sentence each on why (workers spread across clients; API anti-affinity to Postgres node).

Explicitly do NOT add: TLS, auth beyond a token, HA Postgres, autoscaling, Kubernetes-shaped anything, more ML. The brief pre-declares these as negative-value.

## 10. The two README questions — the shape of strong answers

**Q1 (what breaks first at 100×):** at 100× rows, chunk payloads stored as `jsonb` in Postgres become the bottleneck — you're pushing the input dataset through the WAL. Fix: store raw input in object storage, chunks become offset ranges, results likewise. Second in line: single Postgres for job state + results + flagged tx; split the analytical results out. On the stream side, one JetStream subject with a shared consumer caps you; you'd partition by `cc_num` for per-card ordering. Naming *the WAL/payload issue* (not "add more nodes") is what shows you understand your own system.

**Q2 (least happy with):** pick something real, e.g., "the lease/heartbeat logic is hand-rolled and its timeout is a guess; the real version uses a proven job queue (River, or dispatch onto Nomad with a state backend) and lease renewal instead of a fixed TTL." Naming your own queue as the weak point — the thing you're proudest of — reads as senior. Don't pick something cosmetic.

---

## 11. Time-pressure fallback ladder (pre-decided, so day 3 panic can't make it)

If behind by end of Day 2, drop in this order — each drop becomes an honest ADR/README note, which the brief explicitly scores higher than a broken build:
1. Grafana → documented queries only
2. Recorded walkthrough → `DEMO.md` with expected output
3. Producer speed control → fixed 100× with a `--limit`
4. Worker count 3 → 2 (kill-demo still works)
5. Sync `/score` endpoint is **not droppable** (brief: "It isn't [optional] now") — protect it.
