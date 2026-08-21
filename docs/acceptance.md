# Acceptance Matrix

Traceability from every requirement in `docs/references/senior-platform-assignment.md` to a planned
implementation, a planned verification command, the demo evidence that will prove it, and its current
status.

**Status legend**

| Status | Meaning |
|---|---|
| `PLANNED` | Design decided, nothing built |
| `IN PROGRESS` | Partially built, not yet verifiable end to end |
| `BUILT` | Built but not yet verified by its verification command |
| `VERIFIED` | Verification command run and evidence captured |
| `DEFERRED` | Consciously out of scope; rationale recorded in `ADRs.md` |

At the time of writing every row is `PLANNED`. No application code, image, Vagrant configuration or
Nomad jobspec exists yet.

**Verification commands are proposed, not yet executable.** They are recorded here so that the shape of
the proof is fixed before the implementation, rather than being invented after the fact to match
whatever happened to get built.

---

## 1. Required stack

| # | Requirement (source) | Planned implementation | Planned verification command | Planned demo evidence | Status |
|---|---|---|---|---|---|
| S1 | Nomad 1.10+ or 2.x, OSS features only (Required stack) | Single Nomad server + 3 Nomad client agents provisioned by Vagrant. No Enterprise stanzas (no multi-region federation, no Sentinel, no namespaces beyond `default`, no node pools requiring Enterprise). | `nomad version && nomad server members && nomad node status` | `README.md` bring-up transcript showing version string and 4 agents | PLANNED |
| S2 | Traefik v3 as sole ingress, configured via Nomad or Consul provider, not a static route file (Required stack, Part 1.2) | Traefik v3 as a Nomad `system` job on the ingress-eligible client, using the **Traefik Nomad provider** pointed at the Nomad HTTP API. Routes come only from `service` block tags. The only static config is the entrypoint, provider and dashboard setup. | `curl -s http://<ingress>:8081/api/http/routers \| jq '.[].name'` | Screenshot/JSON of the Traefik router table showing `batch-scorer` and `fraud-scorer` routers that appear without any file edit | PLANNED |
| S3 | Service discovery: Nomad native SD or Consul, justified (Required stack) | Nomad-native service discovery. No Consul in the cluster. Justification in ADR-003. | `nomad service list && nomad service info batch-api` | ADR-003 plus `nomad service info` output showing live allocation addresses | PLANNED |
| S4 | PostgreSQL as the relational store (Required stack, Part 1.3) | PostgreSQL 16 as a Nomad `service` job, pinned by constraint to the client that owns the Postgres host volume. | `nomad job status postgres && psql -c '\dt'` | `\dt` listing showing the migrated schema | PLANNED |
| S5 | Stream/queue broker of our choice, justified (Required stack, Part 1.5) | Redis Streams (`XADD`/`XREADGROUP`) with a single consumer group. Justification and the Kafka/NATS comparison in ADR-006. | `redis-cli XINFO STREAM transactions` | `XINFO GROUPS` output showing group, consumers, pending entries and lag | PLANNED |
| S6 | Service language: Python, Go or Rust, with a written rationale (Choosing your language) | **Go** for both services (`batch-scorer`, `fraud-scorer`); **Python** used only offline for training. Rationale in ADR-001. | `go version && go vet ./...` | ADR-001 | PLANNED |
| S7 | Comes up on a machine we control, from a clean checkout, with a documented command (Required stack) | `Vagrantfile` provisioning 4 VMs. One documented sequence: `make up && make deploy`. | `git clone <repo> && cd <repo> && make up && make deploy && make smoke` | README "Clean-checkout bring-up" section, timed transcript from an empty directory | PLANNED |
| S8 | At least 3 Nomad client agents so placement constraints mean something (Required stack) | 3 client VMs with distinct `meta` and `node_class`: `client-1` (`role=data`, hosts Postgres + Redis volumes), `client-2` and `client-3` (`role=compute`). Traefik runs on `client-1` as the fixed ingress address. | `nomad node status -verbose \| grep -c ready` | Node list showing 3 ready clients with distinct classes, plus an allocation table showing the data jobs pinned to `client-1` | PLANNED |

---

## 2. Part 1 — the platform

| # | Requirement (source) | Planned implementation | Planned verification command | Planned demo evidence | Status |
|---|---|---|---|---|---|
| P1.1 | Nomad cluster (server + ≥3 clients) with documented bring-up (Part 1.1) | See S7/S8. `make up` provisions and joins; `make deploy` submits jobs in dependency order. | `make up && nomad node status` | Bring-up transcript | PLANNED |
| P1.2 | Traefik as single ingress; all external HTTP through it; routes discovered (Part 1.2) | Only Traefik binds a host port on the ingress client. Service tasks bind dynamic ports and are reachable only via Traefik. | `curl -f http://<ingress>/batch/healthz` succeeds; direct `curl` to an allocation port from outside the cluster fails | Side-by-side transcript: request through Traefik succeeds, direct request refused | PLANNED |
| P1.3 | Postgres deployed as a Nomad job with a deliberate answer for where its data lives (Part 1.3) | **Static host volume** `/opt/nomad/volumes/pgdata` on `client-1`, declared in the client config and claimed by the job via `volume`/`volume_mount`. Job constrained to the node with that volume. Trade-off (single-node durability, no failover) recorded in ADR-004. | `nomad job stop postgres && nomad job run jobs/postgres.nomad.hcl` then re-query a table written before the stop | Transcript showing a row survives a full job stop/start cycle | PLANNED |
| P1.4 | Schema migrations run as part of deployment, not manually (Part 1.4) | Migrations shipped inside the batch API image and executed by a `prestart` sidecar-less task in the same task group, gated so the API task only starts after migrations exit 0. Versioned, forward-only SQL. | `nomad alloc logs -task migrate <alloc-id>` shows applied versions; `psql -c 'select * from schema_migrations'` | Deploy transcript showing the migration task running before the API task on a fresh cluster | PLANNED |
| P1.5 | Broker deployed as a Nomad job (Part 1.5) | Redis as a Nomad `service` job on `client-1` with a static host volume for AOF persistence. | `nomad job status redis && redis-cli PING` | Job status plus `PONG` | PLANNED |

---

## 3. Part 2 — Service A: `batch-scorer`

| # | Requirement (source) | Planned implementation | Planned verification command | Planned demo evidence | Status |
|---|---|---|---|---|---|
| A1 | Trivial model: TF-IDF + logistic regression on AG News, trained once behind `make train`, artifact committed or published (Part 2) | scikit-learn training script in `training/`, run by `make train`. Exports **JSON** — vocabulary, IDF vector, coefficient matrix, intercepts, class labels. Go implements the forward pass (tokenize → TF-IDF → matmul → softmax). No ONNX, no native runtime. Rationale in ADR-001 and ADR-008. | `make train && ls -la models/agnews.json` | Committed `models/agnews.json` plus a parity test asserting the Go scorer and the Python model agree on a fixed sample | PLANNED |
| A2 | `POST /jobs` accepts a file or JSON array of up to the full 120k training split, returns immediately with a job id, must not block (Part 2) | Handler streams the request body, writes rows into `batch_items` in batches inside one transaction, inserts a `batch_jobs` row with status `queued`, returns `202 Accepted` with the job id. No scoring happens on the request path. | `time curl -s -X POST http://<ingress>/batch/jobs -H 'Content-Type: application/x-ndjson' --data-binary @data/agnews_train.ndjson` | Timed transcript showing the 120k submission returns a job id well before scoring completes, with `GET /jobs/{id}` still `running` | PLANNED |
| A3 | `GET /jobs/{id}` — queued / running / partial counts / done / failed (Part 2) | Status derived from aggregate counts over `batch_items` (`pending`/`in_flight`/`done`/`failed`) joined to the job row. | `watch -n1 'curl -s http://<ingress>/batch/jobs/$JOB \| jq'` | Recording of the counter advancing from 0 to 120,000 | PLANNED |
| A4 | `GET /jobs/{id}/results` — the scored output (Part 2) | Paginated (`?limit=&after=`) NDJSON stream of `{row_id, predicted_label, confidence}` read straight from `batch_items`. | `curl -s 'http://<ingress>/batch/jobs/$JOB/results?limit=5' \| jq` | Sample of scored rows plus a `wc -l` over the full result stream equalling 120,000 | PLANNED |
| A5 | How the work actually gets executed — chosen and explained (Part 2) | **Long-lived worker pool draining a PostgreSQL queue.** Workers are a Nomad `service` job with `count = 3`, spread across compute clients. Each worker claims a chunk with `SELECT ... FOR UPDATE SKIP LOCKED`, scores in-process, writes results and commits. Alternatives (parameterized dispatch job per chunk, fan-out per allocation) compared in ADR-005. | `nomad job status batch-worker` shows 3 allocations on distinct nodes | ADR-005 plus an allocation table showing spread, and per-worker throughput on the Grafana dashboard | PLANNED |
| A6 | Where job state lives, and what happens to an in-flight job when its worker dies — kill a worker mid-job and show us (Part 2) | All job state in Postgres. A claimed chunk carries `claimed_by`, `claimed_at` and a lease deadline. A reaper (or the claim query itself) reclaims chunks whose lease expired, so a dead worker's chunk is picked up by a survivor. Chunks are idempotent — re-scoring a chunk overwrites the same rows by primary key. | `nomad alloc signal -s SIGKILL <alloc-id>` mid-run, then poll `GET /jobs/{id}` to completion | **Worker-failure demo**: transcript showing kill timestamp, the reclaim, and a final count that is still exactly 120,000 with zero duplicates (`SELECT count(*), count(distinct row_id)`) | PLANNED |
| A7 | Can a client safely retry `POST /jobs` without double-processing? (Part 2) | Client-supplied `Idempotency-Key` header. A unique index on that key means a retry returns the original job id and `200` instead of creating a second job. Absent header → server-generated key, documented as "retry is then not safe" in the README. | `curl -X POST ... -H 'Idempotency-Key: abc'` twice, compare returned job ids | Transcript showing two identical POSTs, one job row, identical job id | PLANNED |
| A8 | Backpressure: the 50th concurrent 200k-row submission (Part 2) | Bounded admission: a configurable cap on rows per job (`BATCH_MAX_ROWS`, default 200,000) and on total queued-but-unscored rows across the system. Over the cap → `429 Too Many Requests` with `Retry-After`. Oversized single submission → `413`. | `hey`/`xargs -P` firing 50 concurrent 200k submissions; assert some responses are `429` and the API stays responsive | **Scaling/backpressure demo**: response-code histogram showing `202` then `429`, with `GET /healthz` still `200` throughout and no OOM-killed allocation | PLANNED |
| A9 | Resource stanzas reflect the chosen concurrency model, not copied from a tutorial (Choosing your language) | Worker `resources` sized from a measured single-worker profile: CPU set from observed rows/sec per core, memory set from peak RSS of chunk buffer + model, with `memory_max` for headroom. Chunk size chosen so peak RSS is bounded and independent of job size. | `nomad alloc status <alloc>` compared against `container_memory_working_set_bytes` at peak | A short table in the README: measured peak vs requested, with the reasoning | PLANNED |

---

## 4. Part 3 — Service B: `fraud-scorer`

| # | Requirement (source) | Planned implementation | Planned verification command | Planned demo evidence | Status |
|---|---|---|---|---|---|
| B1 | Producer written by us: reads the dataset, strips `is_fraud`, publishes at a configurable rate (Datasets) | Go producer reading the card CSV, emitting the documented JSON payload to a Redis Stream via `XADD`. `--rate` supports wall-clock, `N×` speed-up, and `max`. Labels are loaded separately into a `ground_truth` table so predictions can be compared after the fact — the label never touches the event payload. | `nomad job dispatch fraud-producer -meta rate=100x -meta limit=50000` | Producer logs plus `XLEN transactions` climbing; a payload sample showing no `is_fraud` field | PLANNED |
| B2 | Consumer scores transactions; flagged transactions land in Postgres (Part 3) | Consumer group reads via `XREADGROUP`, computes logistic regression over `amt`, one-hot `category`, `city_pop`, haversine(`lat`/`long`, `merch_lat`/`merch_long`) using a committed JSON coefficient file, and inserts rows above threshold into `fraud_alerts`. | `psql -c 'select count(*) from fraud_alerts'` | Alert table populated during the replay, plus a precision/recall-style join against `ground_truth` (reported, not tuned) | PLANNED |
| B3 | Delivery semantics stated, with a concrete dedup story on `trans_num`, and how we'd know if it were violated (Part 3) | **At-least-once**, plus database-level dedup: `trans_num` is a unique/primary key, writes use `INSERT ... ON CONFLICT (trans_num) DO NOTHING`, and `XACK` happens only after the commit. Violation detection: a `duplicate_suppressed_total` counter incremented on zero-row conflicts, and an invariant check `count(*) = count(distinct trans_num)`. Recorded in ADR-007. | `psql -c 'select count(*), count(distinct trans_num) from processed_transactions'` — the two must be equal | **Fraud replay demo**: the invariant query returning equal counts after a replay that includes a deliberately re-delivered batch, plus the suppression counter being non-zero | PLANNED |
| B4 | Consumer group / partition handling; scale 1 → 3 → 1 (Part 3) | Single Redis Stream, one consumer group, one consumer name per allocation (derived from `NOMAD_ALLOC_ID`). Redis distributes entries across consumers. On scale-down, the departing consumer's un-acked entries are recovered by survivors via `XAUTOCLAIM` on a min-idle threshold. | `nomad job scale fraud-consumer 3` then `nomad job scale fraud-consumer 1`, watching `XINFO GROUPS` and the pending-entries list | **Scaling demo**: pending-entries count and per-consumer throughput across the 1→3→1 transition, ending with zero orphaned entries and the dedup invariant still holding | PLANNED |
| B5 | Rolling deploys of a stateful consumer — Nomad's default update strategy assumes drainable connections; show what you did instead (Part 3) | `kill_signal = "SIGTERM"` with a generous `kill_timeout`; the consumer traps it, stops reading new entries, finishes and acks in-flight entries, then exits 0. `update` stanza uses `max_parallel = 1`, `health_check = "checks"` and a `min_healthy_time` long enough for the replacement to actually join the group and claim work before the next allocation is touched. `XAUTOCLAIM` is the backstop for anything not acked in time. | `nomad job run jobs/fraud-consumer.nomad.hcl` (v2 image) during an active replay, then compare emitted vs processed counts | **Rolling-deployment demo**: `nomad deployment status` showing a successful staged rollout, alongside `produced_total == count(distinct trans_num)` — zero lost events — and the lag graph showing a bounded, recovering spike rather than a cliff | PLANNED |
| B6 | Consumer lag as a first-class, observable number (Part 3) | The consumer exports `fraud_consumer_lag_entries` (from `XINFO GROUPS` lag / entries-added minus delivered) and `fraud_consumer_lag_seconds` (now minus the event's `unix_time`, replay-clock adjusted), scraped by Prometheus and panelled in Grafana. | `curl -s http://<consumer>/metrics \| grep fraud_consumer_lag` | Grafana panel showing lag rising under a `max`-rate replay and draining, annotated with the deploy | PLANNED |
| B7 | HTTP endpoint through Traefik for single-transaction synchronous scoring, sharing the model with the consumer (Part 3 — now mandatory) | The same binary exposes `POST /score` alongside the consumer loop, using the identical model-loading and feature code path (one shared package, not a reimplementation). Registered as a Nomad service with Traefik tags. | `curl -s -X POST http://<ingress>/fraud/score -d @sample-txn.json \| jq` | Transcript showing a synchronous score, plus a test asserting the sync path and consumer path return identical scores for the same payload | PLANNED |
| B8 | Consumer exposes health and metrics endpoints even though it is not an HTTP service (Part 3) | `/healthz` (process liveness) and `/readyz` (model loaded, Redis reachable, Postgres reachable, last successful read within N seconds) plus `/metrics`. | `curl -s -o /dev/null -w '%{http_code}' http://<consumer>/readyz` | Transcript showing `/readyz` flipping to 503 when Redis is stopped, and Nomad restarting the allocation | PLANNED |

---

## 5. Cross-cutting requirements

| # | Requirement (source) | Planned implementation | Planned verification command | Planned demo evidence | Status |
|---|---|---|---|---|---|
| X1 | Model artifact distribution: how the model reaches an allocation, and how a new model ships (Cross-cutting) | JSON artifacts **baked into the service image** at build time, with the artifact's content hash exposed as a `model_info{version=...}` metric. Shipping a new model therefore requires a new image and a rolling deploy — a deliberate choice, recorded with its cost in ADR-008, alongside the rejected `artifact`-stanza and shared-volume alternatives. | `curl -s http://<ingress>/batch/metrics \| grep model_info` before and after a model bump | README section plus a transcript of a model-version rollout showing the metric changing without dropped requests | PLANNED |
| X2 | Health checks that mean something — a `/health` returning 200 unconditionally is worse than none (Cross-cutting) | Split liveness from readiness everywhere. `/readyz` actually checks dependencies (DB ping, Redis ping, model loaded, recent progress). Nomad `check` blocks target `/readyz`; Traefik only routes to ready allocations. | Stop Postgres, then `curl -s -o /dev/null -w '%{http_code}' http://<alloc>/readyz` → `503` | Transcript of a dependency failure producing an unhealthy check, an allocation restart, and Traefik removing the backend | PLANNED |
| X3 | Secrets: the Postgres password must not be in a jobspec in git (Cross-cutting) | **Nomad variables**. The password is written by a bring-up step (`nomad var put`), read in the jobspec via a `template` block with `nomadVar`, and exposed to the task as an environment variable. No Vault. `git grep` for the password returns nothing. | `git grep -nE '(POSTGRES_PASSWORD\|PGPASSWORD)\s*=\s*["\x27][^"\x27]' -- jobs/` returns no literal | Transcript showing `nomad var list`, the jobspec `template` block, and a clean `git grep` | PLANNED |
| X4 | Observability: Prometheus-format metrics from both services (Cross-cutting) | Both Go services expose `/metrics`. Batch: rows scored/sec, chunk claim latency, queue depth, job states, reclaim events. Fraud: entries processed/sec, lag entries, lag seconds, duplicates suppressed, alerts written. Prometheus discovers targets via the Nomad SD provider. | `curl -s http://<prometheus>:9090/api/v1/targets \| jq '.data.activeTargets[].labels.job'` | Target list showing all services `up`, discovered dynamically | PLANNED |
| X5 | One dashboard or documented queries answering: is it healthy, how far behind is the consumer, what's the batch throughput (Cross-cutting) | One provisioned Grafana dashboard (JSON in `observability/`) with exactly those three questions as row titles, plus the raw PromQL documented in the README for anyone without Grafana. | `curl -s -G http://<prometheus>:9090/api/v1/query --data-urlencode 'query=rate(batch_rows_scored_total[1m])'` | Dashboard screenshot captured during the 120k run and the fraud replay | PLANNED |
| X6 | A rollout you can demonstrate: v2 of either service, zero dropped requests / zero lost events, with evidence (Cross-cutting) | Both are demonstrated. `batch-scorer` v2: `update` stanza with canary + `auto_revert`, proven with a continuous request generator recording zero non-2xx. `fraud-consumer` v2: see B5, proven by event conservation. | `nomad deployment status <id>` alongside the load generator's failure count | **Rolling-deployment demo**: deployment status `successful`, load-generator summary with `0` failures, and the event-conservation query | PLANNED |
| X7 | Datasets pulled with `datasets`/`pandas` in a `make data` target; never committed (Datasets) | `make data` downloads both datasets into `data/`, which is git-ignored in full. A guard in CI/pre-commit rejects any file under `data/`. Model JSON in `models/` **is** committed. | `make data && git status --porcelain` shows no new tracked files | `.gitignore` contents plus a clean `git status` after `make data` | PLANNED |
| X8 | A few tests on the parts considered risky — not comprehensive coverage (Explicitly NOT required) | Four narrow test areas: (1) Go-vs-Python model parity, (2) idempotent chunk re-scoring after a simulated worker death, (3) dedup on repeated `trans_num`, (4) graceful-shutdown ack behaviour. Nothing else. | `make test` | Test output listing those four, with a note in the README on why these and not others | PLANNED |

---

## 6. Deliverables

| # | Requirement (source) | Planned implementation | Planned verification command | Planned demo evidence | Status |
|---|---|---|---|---|---|
| D1 | Git repo with real commit history (Deliverables 1) | Incremental commits per milestone, conventional-ish messages, no single squashed dump. | `git log --oneline \| wc -l` | Commit log | PLANNED |
| D2 | `README.md`: bring-up in one documented command sequence plus how to run the demo (Deliverables 2) | Skeleton created now, filled as each capability lands. | `make up && make deploy && make demo` from a clean clone | The README itself, plus a from-scratch transcript | PLANNED (skeleton exists) |
| D3 | `ADRs.md`: 6–10 short records — decision, alternatives, why, cost. Highest-weighted artifact, written by a human (Deliverables 3) | 9 records, structure created now, prose written by hand. | n/a | `ADRs.md` | PLANNED (structure exists, bodies empty) |
| D4 | `AGENTS.md`: where the agent misled us and what we overrode (Deliverables 4) | Template created now. Entries added **only** as real incidents occur during implementation. Nothing fabricated. | n/a | `AGENTS.md` | PLANNED (template only, zero incidents — by design) |
| D5 | All Nomad jobspecs, Traefik config, migrations, producer/load scripts (Deliverables 5) | `jobs/`, `traefik/`, `migrations/`, `tools/producer/`, `tools/loadgen/`. | `nomad job validate jobs/*.hcl` | Repo tree | PLANNED |
| D6 | `docs/architecture.md` with one diagram (Deliverables 6) | Mermaid diagram, created now; kept in sync as the build proceeds. | n/a | `docs/architecture.md` | PLANNED (proposed diagram exists) |
| D7 | Walkthrough showing: cluster up, 120k batch submitted and completed, worker killed mid-job, stream replaying with lag visible, one rolling deploy (Deliverables 7) | `DEMO.md` with copy-pasteable commands and expected output, plus asciinema recordings for the five scenes. | `make demo` | `DEMO.md` and the recordings | PLANNED |
| D8 | README question 1: which part breaks first at 100× volume, and what would you change (Two questions) | Written after the load numbers exist, so the answer cites measurements rather than intuition. | n/a | README section | PLANNED |
| D9 | README question 2: the piece you're least happy with, and what a real version looks like (Two questions) | Written last, honestly, and cross-referenced to the relevant ADR's "what it costs" section. | n/a | README section | PLANNED |

---

## 7. Explicitly out of scope

Recorded so that their absence reads as a decision rather than an omission. Source: "Explicitly NOT required".

| # | Item | Disposition |
|---|---|---|
| N1 | Model accuracy, hyperparameter tuning, deep learning | DEFERRED — defaults only; no tuning. Accuracy will be reported once and never optimised. |
| N2 | Auth beyond a static bearer token | DEFERRED — optional static bearer token on `POST /jobs` only, or omitted entirely. |
| N3 | Real TLS certificates | DEFERRED — plain HTTP through Traefik. |
| N4 | Kubernetes | DEFERRED — not present in any form. |
| N5 | Frontend | DEFERRED — Grafana is the only UI. |
| N6 | Multi-region / multi-DC / HA Postgres | DEFERRED — described in ADR-004 and the 100× answer, not built. |
| N7 | Comprehensive test coverage | DEFERRED — see X8. |
| N8 | Idiomatic-language showmanship | DEFERRED — plain `net/http`, plain `database/sql`. |

---

## 8. Recorded interpretations

Where the assignment leaves room, this is the reading being built to. Each is deliberate and revisable.

| # | Interpretation | Basis |
|---|---|---|
| I1 | **The required batch demonstration is 120,000 rows** — the full AG News training split — and that is what the walkthrough shows end to end. | Deliverable 7 says "a 120k-row batch job submitted and completed". |
| I2 | **The hard maximum is configurable and defaults to 200,000 rows** per submission (`BATCH_MAX_ROWS`). The service must survive a 200k submission, but 200k is a capacity ceiling, not the demo. | Part 2 says "up to the full 120k training split" for the API contract, while the backpressure question is posed in terms of "the 50th concurrent 200k-row submission". These are reconciled as: demo at 120k, be safe up to a configurable 200k. |
| I3 | **Overload is rejected with `429 Too Many Requests`** and a `Retry-After` header, rather than queued unboundedly or silently dropped. A single submission exceeding `BATCH_MAX_ROWS` is rejected with `413`. | Part 2's backpressure question demands an explicit, observable answer. Rejection is observable; unbounded queueing is not. |
| I4 | **Datasets are never committed.** `data/` is fully git-ignored and populated only by `make data`. | Datasets section: "do not commit them to the repo." |
| I5 | **JSON model artifacts are committed.** `models/*.json` — vocabulary, IDF, coefficients, intercepts, labels — are tracked in git and baked into images at build time. | Part 2 permits "commit or publish the artifact"; the JSON-coefficients approach is the one the brief explicitly endorses at this scale. Committing keeps a clean checkout self-sufficient with no object store. |
| I6 | **Both services are written in Go; Python appears only in offline training.** | "You may use different languages for the two services if you have a reason" — we have no such reason, and one language halves the surface area. |
| I7 | **"Zero dropped requests" is measured, not asserted.** A load generator runs throughout each rollout and its non-2xx count is part of the evidence. | Cross-cutting: "show the evidence." |
| I8 | **The producer is a Nomad job, not a laptop script.** It runs as a parameterized batch job so replay rate and row limit are dispatch parameters. | Part 1 requires the platform pieces to be Nomad jobs; keeping the producer on-cluster makes the replay reproducible from a clean checkout. |

---

## 9. Known gaps at planning time

Requirements from the brief that this planning pass does **not** yet pin down. Each must be closed before
the corresponding row above can move past `PLANNED`.

| # | Gap | Why it is still open |
|---|---|---|
| G1 | Exact chunk size for batch work, and therefore the concrete numbers in the worker `resources` stanza (A9). | Needs a measured single-worker throughput and peak-RSS profile; guessing now would produce exactly the copied-from-a-tutorial stanza the brief warns against. |
| G2 | The precise global backpressure threshold that trips `429` (A8). | Depends on measured drain rate; the mechanism is decided, the number is not. |
| G3 | How ground-truth labels are stored and joined for the after-the-fact comparison (B1). | Two candidates — a `ground_truth` table loaded by `make data`, or a side file the producer writes. Table is the current lean; not yet decided. |
| G4 | Fraud decision threshold and what "flagged" means given <1% positives (B2). | Must be chosen so the dashboard is useful when almost nothing fires; needs the score distribution first. |
| G5 | Whether `XAUTOCLAIM` runs as a periodic sweep in every consumer or as a dedicated reaper (B4/B5). | Both work; the choice affects the rolling-deploy story and will be settled when the consumer is built. |
| G6 | Whether Prometheus and Grafana state also need a host volume, or are acceptable as ephemeral (X4/X5). | Leaning ephemeral with provisioned dashboards, but this needs an explicit line in ADR-004. |
| G7 | Nomad version pinned in the Vagrant provisioner (S1). | Must be a specific 1.10.x or 2.x version, chosen against the actual `service`, `check` and Traefik-provider syntax in use — this is precisely where agent-generated stanzas go wrong. |
