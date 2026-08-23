# Architecture Decision Records

Nine records. Each one follows the format the brief asks for: **decision**, **alternatives considered**,
**why**, **what it costs**.

> **These bodies are intentionally empty.** The assignment calls `ADRs.md` "the single highest-weighted
> artifact" and asks explicitly that it be written by hand, warning that an agent "will produce ADRs that
> read beautifully and record no decision." So this file is scaffolding only: the decision headline, the
> alternatives that must be honestly evaluated, and prompts for the reasoning. The prose gets written by
> a human, after the thing has actually been built and the costs are known rather than guessed.
>
> A record is not done until its **What it costs** section names something genuinely uncomfortable. If
> that section reads as a list of advantages, the record is not finished.

| ID | Decision | Status |
|---|---|---|
| [ADR-001](#adr-001--go-for-both-services-python-for-training-only) | Go for both services, Python for training only | Proposed — body empty |
| [ADR-002](#adr-002--lima-cluster-topology-one-server-three-clients) | Lima cluster topology: one server, three clients | Proposed — body empty, **decision changed** |
| [ADR-003](#adr-003--nomad-native-service-discovery-no-consul) | Nomad-native service discovery, no Consul | Proposed — body empty |
| [ADR-004](#adr-004--static-host-volumes-for-stateful-workloads) | Static host volumes for stateful workloads | Proposed — body empty |
| [ADR-005](#adr-005--postgresql-as-the-batch-job-queue) | PostgreSQL as the batch job queue | Proposed — body empty |
| [ADR-006](#adr-006--redis-streams-as-the-event-broker) | Redis Streams as the event broker | Proposed — body empty |
| [ADR-007](#adr-007--at-least-once-delivery-plus-database-deduplication) | At-least-once delivery plus database deduplication | Proposed — body empty |
| [ADR-008](#adr-008--model-artifacts-baked-into-images) | Model artifacts baked into images | Proposed — body empty |
| [ADR-009](#adr-009--graceful-consumer-rollout) | Graceful consumer rollout | Proposed — body empty |

**Status vocabulary:** `Proposed` → `Accepted` → (`Superseded by ADR-NNN` | `Reversed`). A record that was
tried and abandoned during implementation stays in this file with its outcome recorded; deleting it would
destroy the most useful information in the document.

---

## ADR-001 — Go for both services, Python for training only

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance S6, A1, X1

### Context

<!-- What forced the choice. The brief: pick Python, Go or Rust; the model is trained in Python
     regardless, so something has to carry it across the language boundary. Part 2 fans out 120k-200k
     rows, so the concurrency model is load-bearing and interacts with the Nomad resource stanzas. -->

TODO

### Decision

<!-- One sentence. Go for batch-scorer and fraud-scorer; Python only for the offline training script.
     State whether different languages for the two services was considered and rejected. -->

TODO

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Python end to end (Flask/FastAPI + process pool) | TODO | TODO |
| Rust end to end (Tokio + `ort`) | TODO | TODO |
| Go for batch, Python for the fraud consumer | TODO | TODO |
| Go service + Python inference sidecar over a local socket | TODO | TODO |

<!-- Model-boundary options, decided here and referenced by ADR-008:
     ONNX via skl2onnx + onnxruntime_go | JSON coefficients + hand-written forward pass | Python sidecar.
     The brief says the JSON option is usually right at this scale and that it will say so out loud.
     Record why we agree rather than just noting that it agreed with us. -->

### Why

<!-- Answer concretely:
     - What does Go buy operationally here that the alternatives do not?
     - What does the concurrency model look like, and how does it show up in the resource stanzas?
     - Why is a ~30-line hand-written forward pass acceptable, and what proves it matches scikit-learn? -->

TODO

> **Evidence now exists for the third question.** The forward pass is written and matches scikit-learn
> **to 2.22e-16 across 200 held-out cases** — floating point epsilon, i.e. numerically identical, not
> merely close. `ml/fixtures/agnews_parity.json` pins scikit-learn's own probability distributions and
> `services/shared/model/model_test.go` replays them.
>
> Two details worth putting in the prose, because both were places the reimplementation could have gone
> quietly wrong:
>
> - **Go's regexp could not express the tokenizer.** RE2's `\b` and `\w` are ASCII-only, so a direct
>   transliteration of scikit-learn's `(?u)\b\w\w+\b` splits "café" into "caf". The tokenizer is a rune
>   scan instead, exploiting that the pattern is just "maximal runs of word characters, length ≥ 2".
> - **`Load` rejects artifacts it cannot faithfully score** — `sublinear_tf`, a different `norm`, a
>   different `token_pattern`. Without that, changing the training script would produce a service that
>   starts happily and scores with the wrong maths forever.

### What it costs

<!-- Be specific and uncomfortable. Candidates:
     - Two implementations of the same maths (Python fit, Go forward pass) that can silently drift apart.
     - A new model shape (bigrams, different vectorizer, non-linear model) means writing Go, not swapping a file.
     - No scikit-learn preprocessing available at serve time; tokenization must be reimplemented exactly.
     - Whatever the parity test does NOT cover. -->

TODO

---

## ADR-002 — Lima cluster topology: one server, three clients

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance S1, S7, S8, P1.1
- **Supersedes:** the Vagrant four-VM topology this record originally proposed

### Context

<!-- The brief: everything comes up on a machine we control, from a clean checkout, with a documented
     command; at least 3 Nomad client agents "even if they sit on one host", because placement
     constraints should mean something. Note that the brief explicitly permits "a Vagrantfile,
     multipass script, or docker-compose'd Nomad cluster" — Vagrant was never required. -->

TODO

> **Facts established while building this. Reasoning still to be written.**
>
> The original proposal here was Vagrant with four VMs. That was abandoned during implementation, and
> the record needs to say why in your own words. What forced it:
>
> - **The host is an Apple M1 Pro, 16 GB RAM, with under 10 GB free disk.** Four Ubuntu VMs did not fit
>   on disk, independently of anything else.
> - **Vagrant on Apple Silicon has no good open-source provider.** VirtualBox 7.1+ runs on arm64 but
>   only with arm64 guests, and arm64 boxes are scarce. The viable path is the QEMU provider plus
>   `socket_vmnet`; Parallels and VMware Fusion cost money. Neither Vagrant nor VirtualBox was installed
>   on this machine, but Lima was.
> - **Nomad 1.10.5 was verified to exist**, closing the earlier open item — but it is the *last*
>   community release of the 1.10 line. Everything from 1.10.6 (November 2025) through 1.10.14 (July
>   2026) is Enterprise-only, while 2.0.0–2.0.4 are community releases. The pin moved to **2.0.4**.
> - **Nomad 2.0.0 has no breaking-changes section.** It is the renumbering milestone under IBM's
>   Version-Modification-Fix model, not a rewrite, so 1.11.x configuration syntax carries forward.

### Decision

<!-- One Lima VM (vmType: vz, arm64, 4 vCPU, 8 GiB) running four Nomad agents as systemd services:
     one server plus three clients. Name the node classes and what each client is for — client-1 is the
     data node carrying the host volumes and ingress, client-2 and client-3 are interchangeable compute.
     State the Nomad version and why 2.0.4 rather than 1.10.5. -->

TODO

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Vagrant + QEMU provider + `socket_vmnet`, four VMs | Matches the original plan; closest to "real" separate nodes | TODO — disk, and the Apple Silicon provider chain |
| Vagrant + VirtualBox, four VMs | The conventional answer | TODO — arm64 guest-only, scarce boxes |
| Parallels or VMware Fusion provider | Mature on Apple Silicon | TODO — paid |
| Nomad agents as Docker containers sharing the host daemon | Lightest possible | TODO — weaker isolation, Docker-in-Docker story |
| Three separate Lima VMs, one client each | Genuine node isolation | TODO — disk and RAM budget |
| Three Nomad servers for a real raft quorum | Survives a server loss | TODO |

### Why

<!-- Answer concretely:
     - Why a VM at all rather than containers, given the clients themselves run Docker workloads?
     - Why one VM rather than three or four, and what is genuinely lost by co-locating?
     - The brief allows 3 clients "even if they sit on one host" — is that a concession we are leaning
       on, or is it actually sufficient for what the exercise tests? Answer honestly.
     - What does the data/compute split buy that homogeneous clients would not?
     - Why Nomad 2.0.4 over the 1.10.x LTS line, given the brief permits either? -->

TODO

### What it costs

<!-- Candidates, several now demonstrated rather than hypothetical:
     - A single Nomad server is a single point of failure; losing it loses scheduling and the variables store.
     - Co-located clients share one kernel, one Docker daemon and one page cache. A "node failure" demo
       kills an agent, not a machine — say plainly what that does and does not prove.
     - Capacity has to be hand-declared and hand-divided (cpu_total_compute, memory_total_mb) because
       three clients on one host would each claim the whole machine. Those numbers are now a thing that
       can silently drift from the VM's real size.
     - arm64 cannot fingerprint CPU frequency, so cpu_total_compute is load-bearing rather than an
       optimisation. Remove it and the cluster looks healthy and schedules nothing.
     - client-1 is simultaneously the storage node, the ingress node and the observability node. That is
       three single points of failure wearing one hat.
     - The host had ~5 GB free disk after bring-up. Say what happens when the container images land. -->

TODO

---

## ADR-003 — Nomad-native service discovery, no Consul

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance S2, S3, P1.2, X4

### Context

<!-- The brief lets us pick Nomad native SD or Consul and asks for a justification. Traefik v3 must be
     configured through a provider rather than a static route file, and Prometheus needs to discover
     scrape targets dynamically. -->

TODO

### Decision

<!-- Nomad-native SD. Traefik uses the Nomad provider; Prometheus uses Nomad SD. No Consul agents anywhere. -->

TODO

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Consul for SD + Traefik Consul Catalog provider | TODO | TODO |
| Consul plus Consul Connect service mesh | TODO | TODO |
| Static Traefik file provider | TODO | TODO (explicitly disallowed by the brief — record why it is disallowed, not just that it is) |

### Why

<!-- Answer concretely:
     - What is the actual operational cost of a Consul cluster at this size, and what would it buy?
     - Which Consul features would matter at 100x, and are any of them needed here?
     - How do services address each other without Consul DNS? (template + nomadService? Traefik-mediated?)
       Name the mechanism precisely — this is where agent-generated config tends to be wrong. -->

TODO

> **Answered in practice:** services address each other with a `template` block using the
> `nomadService` function. The migration job resolves PostgreSQL's address that way rather than
> hardcoding a host, and the template blocking until the service registers also orders the migration
> behind the database for free. No DNS, no Consul.
>
> **A cost this choice actually imposed, discovered while building:** Nomad native SD supports only
> `tcp` and `http` checks. `script` checks are Consul-only. A TCP check on PostgreSQL passes while the
> server is still recovering, so choosing Nomad SD directly weakened the health check on the one
> component where a deep check would matter most. Worked around by asserting query-level health in the
> migration job and in `make platform-status`, but it belongs in this record's cost section rather than
> being quietly absorbed. Tracked as gap G11.

### What it costs

<!-- Candidates:
     - No DNS interface; every consumer of an address needs a template render or a Traefik hop.
     - No health-check-driven mesh, no mTLS, no intentions.
     - Nomad SD health checks are less expressive than Consul's.
     - Migrating to Consul later touches every jobspec. -->

TODO

---

## ADR-004 — Static host volumes for stateful workloads

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance P1.3, P1.5, G6

### Context

<!-- Part 1.3 demands "a deliberate answer for where its data lives" for Postgres and accepts host
     volume, CSI, dynamic host volume, or a reasoned "it's ephemeral" — provided it is argued.
     Redis AOF and the Prometheus TSDB face the same question. -->

TODO

> **Now built and verified. Reasoning still to be written.**
>
> Static host volumes `pgdata` and `redisdata` are declared on `client-1` only, and both stateful jobs
> claim them. Demonstrated: a row written to `batch_jobs` survived `nomad job stop -purge postgres`
> followed by a redeploy, and the scheduler rejects the compute nodes with
> `missing compatible host volumes`.
>
> Two things worth capturing in the cost section:
> - `migrate { max_parallel = 0 }` is set on both, because there is genuinely nowhere else for them to
>   go. A node drain does not relocate them; it strands them.
> - Prometheus and Grafana are deliberately ephemeral (gap G6 closed). Scrape config and the
>   dashboard JSON are provisioned from git. Losing the TSDB on restart is acceptable for a local
>   demo; a host volume would be a new decision, not a silent addition.

### Decision

<!-- Static host volumes declared in the client-1 agent config, claimed by volume/volume_mount, with the
     jobs constrained to that node. State explicitly what is durable (Postgres, Redis) and what is
     deliberately ephemeral (Prometheus? Grafana?) and why that split is acceptable. -->

TODO

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Dynamic host volumes (Nomad 1.10+) | TODO | TODO |
| CSI plugin (e.g. `democratic-csi`, hostpath CSI) | TODO | TODO |
| Fully ephemeral Postgres, reseeded on every deploy | TODO | TODO |
| `ephemeral_disk` with `sticky = true` and `migrate = true` | TODO | TODO |

### Why

<!-- Answer concretely:
     - Why is a static host volume the right amount of machinery for a 3-day exercise?
     - What does the node constraint imply, and is that acceptable?
     - The brief says an ADR reading "host volume because X, with more time CSI because Y" scores higher
       than an undocumented CSI setup that doesn't come up. Make X and Y real. -->

TODO

### What it costs

<!-- Candidates:
     - Postgres can only ever run on client-1; if that node dies the data layer is gone until it returns.
     - Nomad will not reschedule the allocation elsewhere — a "failure" the demo must not accidentally trigger.
     - Backups are entirely manual; there is no snapshot story.
     - Directory permissions/UID mismatches between the host and the container are a real failure mode. -->

TODO

---

## ADR-005 — PostgreSQL as the batch job queue

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance A2, A5, A6, A7, A8

### Context

<!-- Part 2 asks how work actually gets executed, where job state lives, what happens to an in-flight
     job when its worker dies, whether POST /jobs can be safely retried, and what happens under
     concurrent oversized submissions. All five are really one question about the queue. -->

TODO

### Decision

<!-- Job and chunk state in Postgres; a long-lived worker pool claiming chunks with
     SELECT ... FOR UPDATE SKIP LOCKED under a lease; results written in the same transaction as the
     claim release. Name the tables and the lease duration. -->

TODO

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Nomad parameterized batch job dispatched per chunk | TODO | TODO |
| Redis (reusing the broker already present) as the work queue | TODO | TODO |
| In-memory queue inside the API process | TODO | TODO |
| Nomad `batch` job per submitted job, with fan-out via `count` | TODO | TODO |

<!-- The parameterized-dispatch option deserves the most honest treatment: it is the most
     Nomad-native answer and the brief lists it first. Say why it lost — scheduler overhead per chunk?
     dispatch rate limits? state still ending up in Postgres anyway? — rather than waving at it. -->

### Why

<!-- Answer concretely:
     - Why is one durable store for job state simpler than two?
     - How does the lease actually make worker death safe, and what is the recovery latency?
     - What exactly makes chunk re-processing idempotent?
     - How does the idempotency key on POST /jobs interact with the queue?
     - Where is the 429 decision made, and against what measured signal? -->

TODO

### What it costs

<!-- Candidates:
     - Postgres becomes the throughput ceiling for the whole batch path; every chunk claim is a write transaction.
     - SKIP LOCKED polling burns connections and wakes workers with nothing to do.
     - Lease expiry means a worker death costs up to one lease duration in latency — quantify it.
     - Duplicate work is possible (not just theoretically) when a worker is slow rather than dead; the
       idempotent write is what saves us, and that is a correctness argument that must hold. -->

TODO

---

## ADR-006 — Redis Streams as the event broker

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance S5, P1.5, B1, B4, B6

### Context

<!-- The brief offers Redis Streams, NATS JetStream, or Kafka/Redpanda and asks for a justification.
     The workload: ~1.85M synthetic transactions replayable at wall-clock, 100x, or as fast as the
     consumer will take, with consumer lag required to be a first-class observable number and a
     1 -> 3 -> 1 consumer scaling demonstration. -->

TODO

### Decision

<!-- One Redis Stream, one consumer group, one consumer name per allocation derived from NOMAD_ALLOC_ID;
     XREADGROUP for delivery, XACK after the database commit, XAUTOCLAIM for orphan recovery.
     State the stream trimming policy (MAXLEN?) and the AOF setting. -->

TODO

> **Evidence now exists.** One stream `transactions`, one group `fraud-scorers`, consumer name
> `fraud-<alloc[:8]>`. Scale 1→3→1 produced deployments that all completed successfully;
> `XINFO GROUPS` at count=3 showed `entries-read=150000`, `lag=0`, `pending=0`. AOF `everysec`,
> `noeviction`. Resetting a replay uses `XTRIM MAXLEN 0`, not `DEL` — deleting the key also
> deletes the group and leaves running consumers in a NOGROUP loop.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Kafka / Redpanda | TODO | TODO |
| NATS JetStream | TODO | TODO |
| Postgres `LISTEN`/`NOTIFY` or a second Postgres queue table | TODO | TODO |
| Redis Pub/Sub (no streams) | TODO | TODO |

### Why

<!-- Answer concretely:
     - What does the consumer-group primitive give us that made the 1 -> 3 -> 1 demo tractable?
     - How is lag computed, and is it honest? (XINFO GROUPS lag vs entries-added-minus-delivered vs
       event-time lag — say which, and what each one misses.)
     - Why is Redis's operational footprint the right trade at 3 nodes, and where does that stop being true? -->

TODO

### What it costs

<!-- Candidates:
     - No partitions; ordering guarantees are weaker than Kafka's per-partition ordering, and the
       consumer must not depend on order — verify that claim.
     - Retention is memory-bound; a MAXLEN trim can silently drop unconsumed entries under a fast replay.
     - AOF durability is not the same as a replicated log; a Redis loss loses un-acked events.
     - The pending-entries list grows unboundedly if a consumer dies without XAUTOCLAIM running. -->

TODO

---

## ADR-007 — At-least-once delivery plus database deduplication

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance B3, B4, B5, A6

### Context

<!-- Part 3: state which delivery semantics you built and how you would know if they were violated.
     The dataset hands us trans_num as a genuine unique key, so the brief expects a concrete dedup
     story rather than a hand-waved one. -->

TODO

### Decision

<!-- At-least-once. trans_num as the primary key; INSERT ... ON CONFLICT DO NOTHING; XACK strictly
     after the database commit. Name the invariant that must hold and the metric that detects violation. -->

TODO

> **Evidence now exists.** `XGROUP SETID … 0` re-delivered the same 50k events.
> `fraud_duplicates_suppressed_total` rose to 25,000 on one replica; the table stayed at
> `count(*) = count(DISTINCT trans_num) = 50000`. A unit test fails the consumer if persist
> errors and an ack still goes out. The invariant held after scale, rollout and a SIGKILL.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| At-most-once (ack before processing) | TODO | TODO |
| Effectively-once via a transactional outbox / two-phase pattern | TODO | TODO |
| Dedup in application memory (LRU of seen `trans_num`) | TODO | TODO |
| Dedup in Redis (SET NX with TTL) | TODO | TODO |

### Why

<!-- Answer concretely:
     - Why is ack-after-commit the ordering that makes at-least-once safe, and what breaks if reversed?
     - Why is the database the right dedup boundary rather than memory or Redis?
     - Detection: what query or counter would surface a violation, and would it surface it *in the demo*
       or only in principle? Run it deliberately against a re-delivered batch. -->

TODO

### What it costs

<!-- Candidates:
     - Every event costs a database round trip; the DB becomes the consumer's throughput ceiling.
     - The dedup table grows with the dataset and needs a retention story that does not exist here.
     - "Effectively once" only covers the database write; a side effect (a metric, an alert, a webhook)
       still fires more than once. Name which of ours are not idempotent.
     - A crash between commit and XACK guarantees a redelivery — the happy path relies on the conflict
       clause being correct, so a schema mistake becomes a silent correctness bug. -->

TODO

---

## ADR-008 — Model artifacts baked into images

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance A1, X1, I5

### Context

<!-- Cross-cutting: how does a trained model reach an allocation — baked into the image, artifact stanza
     from object storage, or a shared volume? And how do you ship a new model without a full redeploy,
     or do you deliberately require one? Serving in Go makes "just swap the artifact" a different
     problem than it is in Python. -->

TODO

### Decision

<!-- JSON artifacts (vocabulary, IDF, coefficients, intercepts, labels) committed to git under models/
     and copied into the service images at build time. A new model requires a new image and a rolling
     deploy — deliberately. Model identity exposed as a model_info metric with the artifact's content hash. -->

TODO

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Nomad `artifact` stanza pulling from object storage (MinIO/S3) | TODO | TODO |
| Shared host volume holding the model, mounted read-only by every allocation | TODO | TODO |
| Nomad variables carrying the artifact, rendered by a `template` block | TODO | TODO |
| Hot reload: watch the file and swap the model in-process without restarting | TODO | TODO |

### Why

<!-- Answer concretely:
     - Why is an immutable image+model pair worth losing hot-swap for? (Reproducibility? One artifact to
       roll back? No drift between what the parity test tested and what is serving?)
     - Why is committing a JSON model acceptable when committing datasets is not? Give the size number.
     - What is the actual size of the AG News TF-IDF vocabulary JSON, and does it stay reasonable?
       If it does not, say what was done (min_df? max_features?) and that it is a serving-driven choice. -->

TODO

### What it costs

<!-- Candidates:
     - Model iteration requires a full build-and-deploy cycle; a data scientist cannot ship a model.
     - Image size grows with the vocabulary.
     - Rolling a model and rolling code are the same operation, so a model rollback drags code with it.
     - A committed artifact in git is a binary-ish blob in version control forever. -->

TODO

---

## ADR-009 — Graceful consumer rollout

- **Status:** Proposed
- **Date:** TODO
- **Relates to:** acceptance B4, B5, B6, X6

### Context

<!-- Part 3 calls this "the interesting one": Nomad's default update strategy assumes a service you can
     drain connections from. A stream consumer holds claimed-but-unacked entries instead of open
     connections, so "healthy" and "safe to replace" are not the same condition. -->

TODO

### Decision

<!-- SIGTERM trapped by the consumer: stop reading new entries, finish and ack in-flight ones, exit 0.
     kill_timeout sized above the worst-case in-flight drain. update stanza: max_parallel = 1,
     health_check = "checks", min_healthy_time long enough for the replacement to join the group and
     claim work. XAUTOCLAIM as the backstop. State the actual numbers. -->

TODO

> **Evidence now exists.** `SERVICE_VERSION=v2` rolled as deployment `7caa1df4` (job version 11):
> `max_parallel=1` placed 1, waited for healthy, placed the second, status **successful**.
> The invariant was unchanged across the cutover. `kill_timeout=45s` vs a 20s drain.
> A SIGKILL at max rate often finds `pending=0` because a 200-event batch commits in tens of
> milliseconds — say that honestly. Correctness does not depend on the drain.

### Alternatives considered

| Alternative | Evaluated on | Rejected because |
|---|---|---|
| Nomad default rolling update, untouched | TODO | TODO |
| Canary + `auto_revert` (as used for the stateless batch API) | TODO | TODO |
| Blue/green: stand up the v2 consumer group alongside v1, then cut over | TODO | TODO |
| Stop the consumer entirely, deploy, restart — accept lag instead of complexity | TODO | TODO |

### Why

<!-- Answer concretely:
     - Why does the default strategy specifically fail here — what is the failure mode, in one sentence?
     - What does the readiness check assert such that min_healthy_time is meaningful for a consumer that
       serves no traffic? (Has it joined the group? Claimed an entry? Advanced its cursor?)
     - How is "zero lost events" *measured* rather than asserted?
     - Where does XAUTOCLAIM sit in this, and is it a backstop or a load-bearing part of the design? -->

TODO

### What it costs

<!-- Candidates:
     - A long kill_timeout makes every deploy slow and delays a genuinely stuck allocation being killed.
     - max_parallel = 1 makes rollout time scale linearly with consumer count.
     - Lag spikes during the rollout — bounded, but non-zero. Quantify the spike from the demo.
     - The graceful path depends on the process actually receiving SIGTERM; a hard kill or OOM bypasses
       all of it and falls back to XAUTOCLAIM. Say what the worst case then looks like. -->

TODO
