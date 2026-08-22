# Architecture

> **Part 1 built.** Real and running, verified by `make cluster-status` and `make platform-status`:
> the Lima VM, the Nomad server, all three client agents, the two static host volumes, **PostgreSQL**,
> **Redis**, **Traefik**, and the schema migrations. Still proposed: both services, the producer,
> Prometheus and Grafana.
>
> The diagram is corrected against reality as each layer lands. A diagram that no longer matches the
> running system is worse than no diagram.

---

## System diagram

Everything below runs inside a **single Lima VM** (`vmType: vz`, arm64, 4 vCPU, 8 GiB). The four Nomad
agents are separate systemd services sharing one kernel and one Docker daemon. The assignment permits
three clients "even if they sit on one host"; what makes them meaningful is that they are not
interchangeable — only `client-1` declares host volumes, so the scheduler physically cannot place a
stateful job anywhere else.

```mermaid
graph TB
    operator["Operator / client<br/>curl, load generator<br/>127.0.0.1:4646 · 127.0.0.1:8080"]

    subgraph vm["Lima VM &nbsp;&nbsp;nomad-cluster &nbsp;&nbsp;(vz · arm64 · 4 vCPU · 8 GiB)"]

    subgraph server["nomad-server.service &nbsp;&nbsp;(4646/4647/4648)"]
        nomad["Nomad server 2.0.4<br/>scheduler · raft state<br/>native service discovery<br/>variables (secrets)"]
    end

    subgraph c1["nomad-client@1 &nbsp;&nbsp;node_class=data &nbsp;&nbsp;(5646/5647)<br/>4000 MHz · 2800 MB · ports 20000-21999"]
        traefik["Traefik v3<br/>:80 ingress<br/>Nomad provider"]
        pg[("PostgreSQL 17<br/>batch queue · results<br/>fraud alerts · ground truth")]
        redis[("Redis Streams<br/>stream: transactions<br/>group: fraud-scorers")]
        prom["Prometheus<br/>Nomad SD"]
        graf["Grafana<br/>provisioned dashboard"]
        volpg[/"host volume<br/>pgdata"/]
        volrd[/"host volume<br/>redisdata"/]
    end

    subgraph c2["nomad-client@2 &nbsp;&nbsp;node_class=compute &nbsp;&nbsp;(5656/5657)<br/>4000 MHz · 1950 MB · ports 22000-23999"]
        api["batch-scorer API<br/>POST /jobs · GET /jobs/:id<br/>GET /jobs/:id/results"]
        migrate["migrate<br/>prestart task"]
        bw2["batch-worker<br/>alloc 1"]
        fc2["fraud-consumer<br/>alloc 1 · POST /score"]
    end

    subgraph c3["nomad-client@3 &nbsp;&nbsp;node_class=compute &nbsp;&nbsp;(5666/5667)<br/>4000 MHz · 1950 MB · ports 24000-25999"]
        bw3["batch-worker<br/>allocs 2-3"]
        fc3["fraud-consumer<br/>allocs 2-3"]
        producer["fraud-producer<br/>parameterized batch job<br/>rate: wall-clock · 100x · max"]
    end

    end

    operator -->|"HTTP :8080 -> :80"| traefik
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

**Built:** the Lima VM, the Nomad server, all three client agents with their node classes and resource
slices, the two static host volumes, PostgreSQL, Redis, Traefik, and the migration job.
**Still proposed:** the batch and fraud services, the producer, Prometheus and Grafana.

**Reading the arrows:** solid arrows are data or request paths; dotted arrows are control-plane paths
(service discovery, target discovery, secret rendering). Dashed-outline boxes are static host volumes on
the node's filesystem, not Nomad-managed storage.

---

## Cluster topology

| Agent | Role | `node_class` | HTTP/RPC | Dynamic ports | CPU / Memory | Hosts |
|---|---|---|---|---|---|---|
| `server-1` | Nomad server (single, no quorum) | n/a | 4646/4647 | — | — | Scheduler, raft state, service catalog, variables |
| `client-1` | Data + ingress + observability | `data` | 5646/5647 | 20000–21999 | 4000 MHz / 2800 MB | Traefik, PostgreSQL, Redis, Prometheus, Grafana, host volumes |
| `client-2` | Compute | `compute` | 5656/5657 | 22000–23999 | 4000 MHz / 1950 MB | batch API + migration task, batch workers, fraud consumers |
| `client-3` | Compute | `compute` | 5666/5667 | 24000–25999 | 4000 MHz / 1950 MB | batch workers, fraud consumers, fraud producer |

Three clients exist so that placement constraints are load-bearing rather than decorative: the stateful
jobs *must* land on `client-1` because that is where their host volumes are, and the stateless jobs are
*spread* across `client-2` and `client-3` so that killing one proves something.

This was verified rather than assumed. A throwaway probe job with two groups — one requiring the
`pgdata` host volume, one constrained to `node.class = compute` with a spread — placed as:

```
needs-storage  ->  client-1
compute-only   ->  client-2
compute-only   ->  client-3
```

and the scheduler's rejection reasons named the mechanism directly: `missing compatible host volumes`
filtered two nodes for the first group, `${node.class} = compute` filtered one for the second.

### Consequences of co-location

Four agents share one kernel, one Docker daemon and one page cache. Two things follow that would not
apply to four separate machines:

- **Every per-agent resource must be explicitly unique** — `data_dir`, HTTP and RPC ports, the dynamic
  port range, and `cgroup_parent`. The dynamic port range is the dangerous one: overlapping ranges let
  two clients hand the same host port to two different allocations, which fails intermittently and
  looks like a networking bug rather than a configuration error.
- **Capacity must be declared, not fingerprinted.** Each client would otherwise claim the whole VM, so
  the scheduler would see three times the real capacity. See `docs/assumptions.md` for the split and for
  the arm64 CPU-fingerprinting problem that makes `cpu_total_compute` mandatory rather than optional.

A "node failure" in this topology is an agent being killed, not a machine being lost. That is an honest
limitation of the shape and belongs in ADR-002's cost section.

---

## Data layer

### Placement is enforced, not requested

Both stateful jobs claim a static host volume that only `client-1` declares. The scheduler filters the
compute nodes with `missing compatible host volumes`, so no configuration mistake can land the database
on a node without its data. Each also carries a redundant `node.class = data` constraint — redundant
today, but it preserves the intent if the volume ever moves.

`migrate { max_parallel = 0 }` on both: on a node drain there is nowhere for them to go, and pretending
otherwise would produce a stuck evaluation rather than a useful failure.

### Durability

`pgdata` and `redisdata` are directories on the guest filesystem, declared in `client-1`'s agent config.
Verified: a row written to `batch_jobs`, then `nomad job stop -purge postgres` (allocation destroyed),
then `make deploy` — the row is still there.

Two details that are easy to get wrong:

- **`PGDATA` is a subdirectory of the mount**, not the mount itself. The PostgreSQL image refuses to
  initialise into a directory that is not empty, and a host volume mount point is never guaranteed to be.
- **Redis runs AOF with `appendfsync everysec` and RDB disabled**, with `maxmemory-policy noeviction`.
  Eviction would silently drop unconsumed stream entries under memory pressure, which would quietly
  break the event-conservation claim the rolling-deploy demo depends on. Refusing writes is a loud
  failure; evicting is a silent one.

### Health checking, and its limit

Nomad's native service discovery supports only `tcp` and `http` checks. `script` checks require Consul,
which ADR-003 rejected. That matters here: PostgreSQL binds its port during startup while still
recovering, so a TCP check passes before the database can serve a query.

Rather than pretend a TCP check is a readiness check, the gap is closed in two places:

- the migration job runs `pg_isready` and then real SQL on every deploy, so a database that listens but
  cannot serve fails the deployment loudly;
- `make platform-status` asserts a live `SELECT version()` and a Redis `PING`, not merely a port.

Both checks also carry `check_restart`, so a sustained failure restarts the allocation instead of only
turning a dashboard red. Tracked as gap G11.

### Migrations

```
make deploy ─→ db-migrate (batch, on a compute node)
                  │
                  ├─ template: PGHOST/PGPORT  ←── nomadService "postgres"   (native SD)
                  ├─ template: PGPASSWORD     ←── nomadVar "nomad/jobs"     (secret)
                  ├─ template: 001_batch.sql  ←── file("../../db/migrations/…")
                  └─ template: 002_fraud.sql  ←── file("../../db/migrations/…")
                         │
                         ▼
                  per migration: BEGIN; advisory lock; DDL; record checksum; COMMIT
```

The database address comes from Nomad service discovery rather than a hardcoded host, which is native SD
doing real work rather than being asserted in an ADR. The template also blocks until `postgres` is
registered, which orders the migration behind the database for free.

A batch job rather than a `prestart` task in a service group: prestart runs once per allocation, so three
batch workers would run migrations three times concurrently on every deploy. Once per deployment is what
"part of deployment" actually means.

---

## Ingress

```
macOS  ──:8080──┐
                │   Lima forwards ONLY :80 and :8081.
macOS  ──:8081──┤   Everything else matches a catch-all `ignore` rule.
                ▼
        ┌───────────────────────────────┐
        │ Traefik 3.7.7                 │   network_mode = "host"
        │  web      :80                 │   binds 0.0.0.0 in the guest
        │  traefik  :8081  dash/api     │
        └───────────┬───────────────────┘
                    │ Nomad provider (watch=true)
                    ▼
            Nomad service catalog
                    │  tags: traefik.enable=true
                    │        traefik.http.routers.<n>.rule=...
                    ▼
        allocations on dynamic ports 20000-25999
        (never forwarded by Lima — unreachable from outside)
```

### Routes are discovered, never written

There is no static route file in this repository. Every Traefik flag configures entrypoints, the
provider, or observability; none names a route, host or backend. A service becomes routable purely by
registering with `traefik.*` tags. `make validate-layout` fails if a static route file appears, and
also rejects Traefik v2 `traefik.frontend.*` syntax, which v3 ignores silently.

Verified with a throwaway probe: a tagged `whoami` job with `count = 2` produced router `whoami@nomad`
with two load-balanced backends, without touching any Traefik configuration.

### Two things that were silently wrong before they were checked

- **`exposedByDefault` defaults to `true`.** Left alone, Traefik publishes a route for every registered
  Nomad service — including PostgreSQL and Redis, putting the database behind the public entrypoint.
  Nothing errors; the routes simply exist. `make platform-status` now asserts they do not.
- **`--api.insecure=true` binds the dashboard to an entrypoint named exactly `traefik`**, creating it at
  `:8080` if absent. Naming the admin entrypoint `admin` left the dashboard on an unpublished port
  while `/ping` answered on `:8081` — the health check passed and the API was unreachable, with nothing
  reporting a problem.

### Why host networking

Nomad's docker driver publishes container ports on the node's own address (`192.168.5.15:80`), not on
`0.0.0.0`. Lima's forwarder only handles `0.0.0.0` listeners, so it logged
`Not forwarding TCP 192.168.5.15:80` and the ingress was unreachable from the host while working
perfectly inside the VM.

`network_mode = "host"` makes Traefik bind `0.0.0.0` in the guest so Lima forwards it. Allocations keep
the default behaviour and stay unforwarded — which is the property we want. Note the boundary is Lima's,
not the cluster's: inside the VM any allocation port is reachable from any other (gap G16).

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
