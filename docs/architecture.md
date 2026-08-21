# Architecture

> **Proposed, not built.** This describes the intended system. Nothing here exists yet. The diagram will
> be corrected against reality as the implementation lands — a diagram that no longer matches the running
> system is worse than no diagram.

---

## System diagram

```mermaid
graph TB
    operator["Operator / client<br/>curl, load generator"]

    subgraph server["server-1 &nbsp;&nbsp;(Nomad server)"]
        nomad["Nomad server<br/>scheduler · raft state<br/>native service discovery<br/>variables (secrets)"]
    end

    subgraph c1["client-1 &nbsp;&nbsp;(node_class = data)"]
        traefik["Traefik v3<br/>:80 ingress<br/>Nomad provider"]
        pg[("PostgreSQL 16<br/>batch queue · results<br/>fraud alerts · ground truth")]
        redis[("Redis Streams<br/>stream: transactions<br/>group: fraud-scorers")]
        prom["Prometheus<br/>Nomad SD"]
        graf["Grafana<br/>provisioned dashboard"]
        volpg[/"host volume<br/>pgdata"/]
        volrd[/"host volume<br/>redisdata"/]
    end

    subgraph c2["client-2 &nbsp;&nbsp;(node_class = compute)"]
        api["batch-scorer API<br/>POST /jobs · GET /jobs/:id<br/>GET /jobs/:id/results"]
        migrate["migrate<br/>prestart task"]
        bw2["batch-worker<br/>alloc 1"]
        fc2["fraud-consumer<br/>alloc 1 · POST /score"]
    end

    subgraph c3["client-3 &nbsp;&nbsp;(node_class = compute)"]
        bw3["batch-worker<br/>allocs 2-3"]
        fc3["fraud-consumer<br/>allocs 2-3"]
        producer["fraud-producer<br/>parameterized batch job<br/>rate: wall-clock · 100x · max"]
    end

    operator -->|"HTTP :80"| traefik
    traefik -->|"routes from<br/>service tags"| api
    traefik -->|"routes from<br/>service tags"| fc2
    traefik --> graf

    nomad -.->|"service catalog"| traefik
    nomad -.->|"target discovery"| prom
    nomad -.->|"PG password<br/>via template"| api

    migrate -->|"schema migrations<br/>before API starts"| pg
    api -->|"enqueue rows<br/>read status + results"| pg
    bw2 -->|"claim chunk<br/>FOR UPDATE SKIP LOCKED<br/>write results"| pg
    bw3 -->|"claim chunk<br/>FOR UPDATE SKIP LOCKED<br/>write results"| pg

    producer -->|"XADD<br/>is_fraud stripped"| redis
    producer -->|"labels only"| pg
    redis -->|"XREADGROUP"| fc2
    redis -->|"XREADGROUP"| fc3
    fc2 -->|"ON CONFLICT DO NOTHING<br/>then XACK"| pg
    fc3 -->|"ON CONFLICT DO NOTHING<br/>then XACK"| pg

    pg --- volpg
    redis --- volrd

    prom -->|"scrape /metrics"| api
    prom -->|"scrape /metrics"| bw2
    prom -->|"scrape /metrics"| bw3
    prom -->|"scrape /metrics"| fc2
    prom -->|"scrape /metrics"| fc3
    prom -->|"scrape /metrics"| traefik
    graf -->|"PromQL"| prom

    classDef data fill:#e8f0fe,stroke:#3367d6,color:#12224a
    classDef compute fill:#e6f4ea,stroke:#137333,color:#0d2a17
    classDef ctrl fill:#fef7e0,stroke:#b06000,color:#3d2200
    classDef vol fill:#f1f3f4,stroke:#5f6368,color:#202124,stroke-dasharray: 4 3
    classDef ext fill:#fce8e6,stroke:#c5221f,color:#3d0f0e

    class pg,redis data
    class api,bw2,bw3,fc2,fc3,producer,migrate compute
    class nomad,traefik,prom,graf ctrl
    class volpg,volrd vol
    class operator ext
```

**Reading the arrows:** solid arrows are data or request paths; dotted arrows are control-plane paths
(service discovery, target discovery, secret rendering). Dashed-outline boxes are static host volumes on
the node's filesystem, not Nomad-managed storage.

---

## Cluster topology

| Node | Role | Nomad `node_class` | Hosts |
|---|---|---|---|
| `server-1` | Nomad server (single, no quorum) | n/a | Scheduler, raft state, service catalog, variables |
| `client-1` | Data + ingress + observability | `data` | Traefik, PostgreSQL, Redis, Prometheus, Grafana, host volumes |
| `client-2` | Compute | `compute` | batch API + migration task, batch workers, fraud consumers |
| `client-3` | Compute | `compute` | batch workers, fraud consumers, fraud producer |

Three clients exist so that placement constraints are load-bearing rather than decorative: the stateful
jobs *must* land on `client-1` because that is where their host volumes are, and the stateless jobs are
*spread* across `client-2` and `client-3` so that killing one node proves something.

---

## Request and data paths

### Batch path (Service A)

1. A client `POST`s up to 120,000 rows (hard cap configurable to 200,000) to Traefik with an
   `Idempotency-Key`.
2. Traefik routes to a `batch-scorer` API allocation discovered from its Nomad service registration.
3. The API streams the body into `batch_items`, creates a `batch_jobs` row in state `queued`, and returns
   `202` with a job id. It does no scoring.
4. Workers poll for unclaimed chunks, claim them under a lease with `FOR UPDATE SKIP LOCKED`, score
   in-process using the baked-in JSON model, and write results in the same transaction that releases the
   chunk.
5. A worker death leaves a chunk with an expired lease; a survivor reclaims it. Because results are
   written by primary key, re-scoring a chunk is idempotent.
6. `GET /jobs/{id}` aggregates chunk state into queued / running / partial / done / failed.
   `GET /jobs/{id}/results` pages the scored rows back out.

**Backpressure:** admission is bounded. Beyond the configured limit on queued-but-unscored rows, the API
returns `429` with `Retry-After`; a single submission over `BATCH_MAX_ROWS` returns `413`. Nothing queues
unboundedly.

### Streaming path (Service B)

1. The producer, a parameterized Nomad batch job, reads the card dataset, **strips `is_fraud`**, and
   `XADD`s events to the `transactions` stream at the dispatched rate. Labels go separately into a
   ground-truth table so predictions can be compared after the fact.
2. Consumers read via `XREADGROUP` as members of one consumer group, one consumer name per allocation
   derived from `NOMAD_ALLOC_ID`.
3. Each event is scored with the committed JSON coefficients. Above-threshold events are written to
   `fraud_alerts`; every event is recorded by `trans_num` with `ON CONFLICT DO NOTHING`.
4. `XACK` happens **only after** the database commit. That ordering is what makes at-least-once safe:
   a crash in between causes a redelivery, which the unique key absorbs.
5. Orphaned pending entries from a departed consumer are recovered with `XAUTOCLAIM`.
6. The same binary exposes `POST /score` through Traefik for synchronous single-transaction scoring,
   using the identical model and feature code as the consumer loop.

---

## Cross-cutting concerns

| Concern | Where it lives in the diagram |
|---|---|
| **Ingress** | Only Traefik binds a host port. Service tasks use dynamic ports and are unreachable from outside except through Traefik. |
| **Service discovery** | Nomad-native. Traefik reads the Nomad provider; Prometheus uses Nomad SD. No Consul. |
| **Secrets** | The Postgres password lives in a Nomad variable, rendered into the task by a `template` block. It never appears in a jobspec in git. |
| **Migrations** | A `prestart` task in the API group, ordered before the API task. Deployment runs them; no human does. |
| **State** | Everything durable is in Postgres or Redis, both on `client-1` host volumes. Service allocations hold no state worth keeping. |
| **Model artifacts** | JSON, committed to git, baked into images at build time. Version surfaced as a `model_info` metric. |
| **Health** | `/healthz` is liveness; `/readyz` checks real dependencies. Nomad checks and Traefik routing both key off `/readyz`. |

---

## What this diagram deliberately does not show

- **No Consul.** Service discovery is Nomad-native; see ADR-003.
- **No CSI, no dynamic host volumes.** Static host volumes only; see ADR-004.
- **No Kafka, no NATS.** Redis Streams; see ADR-006.
- **No TLS, no service mesh, no auth beyond an optional static bearer token.** Explicitly out of scope in
  the brief.
- **No HA anywhere.** One Nomad server, one Postgres, one Redis. Single points of failure are named as
  such in the ADRs and in the 100× answer rather than hidden.

---

## Known open questions

Tracked as gaps `G1`–`G7` in [`docs/acceptance.md`](acceptance.md). The ones that could still change this
diagram:

- Whether Prometheus and Grafana need host volumes or are acceptably ephemeral (`G6`).
- Whether `XAUTOCLAIM` runs inside every consumer or as a dedicated reaper allocation (`G5`).
- Whether ground-truth labels are loaded into Postgres by `make data` or written by the producer (`G3`).
