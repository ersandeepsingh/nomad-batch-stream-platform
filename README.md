# nomad-batch-stream-platform

A HashiCorp Nomad platform running two ML services with deliberately different runtime shapes: a batch
bulk-scoring API (`batch-scorer`) and a streaming classifier (`fraud-scorer`). The models are trivial by
design. The system around them — placement, service discovery, durable state, failure handling,
backpressure, rollouts and observability — is the point.

> **Status: scaffold only.** No platform or service code exists yet. The repository structure, the
> version pins and the `make` command interface are in place; everything below them is a skeleton marked
> `TODO`. Requirement-by-requirement tracking lives in [`docs/acceptance.md`](docs/acceptance.md);
> decisions live in [`ADRs.md`](ADRs.md).

---

## Developer commands

`make` is the only entry point. Run `make help` for this list at the terminal.

Reserved targets exist but are **not implemented**: each one exits with status 2 and names the milestone
it belongs to. None of them will pretend to have succeeded.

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
| `make data` | **Reserved** | Download the datasets into `data/` without committing them. |
| `make train` | **Reserved** | Train and export versioned JSON models into `ml/artifacts/`. |
| `make build` | **Reserved** | Build the service and producer artifacts. |
| `make test` | **Reserved** | Run unit, parity, integration and failure tests. |
| `make up` | **Reserved** | Provision and start the local Nomad environment. |
| `make deploy` | **Reserved** | Run schema migrations and deploy the platform jobs. |
| `make demo` | **Reserved** | Run the documented end-to-end demonstration. |
| `make down` | **Reserved** | Stop workloads without destroying durable data. |
| `make destroy` | **Reserved** | Destroy the local environment and its state. |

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

**Planned shape:** one Nomad server and three Nomad clients on Vagrant-provisioned VMs. `client-1` is the
data node (Postgres, Redis, Traefik, Prometheus, Grafana, and the static host volumes they need);
`client-2` and `client-3` are compute nodes running batch workers and fraud consumers. Traefik v3 is the
only external ingress and discovers its routes from Nomad service registrations.

| Component | Role | Node placement |
|---|---|---|
| Nomad server | Scheduling, state, Nomad variables, native service discovery | `server-1` |
| Traefik v3 | Sole ingress; routes from the Nomad provider | `client-1` |
| PostgreSQL | Batch job queue, batch results, fraud alerts, ground truth | `client-1` (host volume) |
| Redis Streams | Transaction event stream + consumer group | `client-1` (host volume) |
| `batch-scorer` API | Accepts jobs, reports status, serves results | compute nodes |
| `batch-scorer` workers | Drain the Postgres queue and score chunks | compute nodes |
| `fraud-producer` | Replays the card dataset at a configurable rate | compute nodes |
| `fraud-consumer` | Consumer group member + synchronous `/score` endpoint | compute nodes |
| Prometheus / Grafana | Metrics scrape and the one dashboard | `client-1` |

---

## Prerequisites

> TODO — exact versions once the Vagrant provisioner is pinned.

| Tool | Version | Notes |
|---|---|---|
| Vagrant | TODO | |
| VirtualBox (or libvirt) | TODO | |
| Nomad CLI | TODO (1.10+) | Only needed on the host if you want to drive the cluster from outside the VMs |
| Go | TODO | Only for local builds/tests |
| Python | TODO | Only for `make data` and `make train` |
| `jq`, `curl`, `psql`, `redis-cli` | any recent | Used throughout the demos |

**Host resource budget:** TODO — RAM and CPU required for four VMs.

---

## Clean-checkout bring-up

> **Not working yet.** The bring-up sequence below is the intended shape, not a working procedure.
> Every command in it is a reserved target that currently exits non-zero. Do not treat this section as
> complete until this note is gone and a from-scratch transcript is attached.

The goal is a single documented sequence that works from an empty directory:

```bash
git clone <repo-url>
cd nomad-batch-stream-platform

make doctor    # WORKS TODAY — check the local toolchain before starting
make validate  # WORKS TODAY — offline scaffold and pin checks

make up        # RESERVED — provision and join the Nomad cluster (1 server + 3 clients)
make data      # RESERVED — download AG News + card-transaction datasets into ./data
make train     # RESERVED — fit both models, emit JSON artifacts into ./ml/artifacts
make deploy    # RESERVED — submit platform + service jobs in order, run migrations
make demo      # RESERVED — run the documented end-to-end demonstration
```

**Expected end state:** TODO — node count, job list, and the URLs that should answer.

---

## Deployment

> TODO — what `make deploy` actually does, in order, and how to run each step by hand.

- Job submission order and why it matters — TODO
- Schema migrations as a deployment step, not a manual one — TODO
- Secrets: seeding the Postgres password into Nomad variables — TODO
- Where the images come from and how they reach the clients — TODO
- Rollback — TODO

---

## Batch demo

> TODO — submit the full 120,000-row AG News training split, watch it complete.

Covers: `POST /jobs` returning immediately, partial counts advancing, results retrieval, and the
idempotent-retry behaviour.

```bash
# TODO
```

**Expected output:** TODO — job id, status transitions, final count of 120,000.

---

## Worker-failure demo

> TODO — kill a batch worker mid-job and show the job still completes exactly once.

Covers: where job state lives, lease expiry and chunk reclaim, and the no-duplicates invariant.

```bash
# TODO
```

**Expected output:** TODO — kill timestamp, reclaim log line, final `count(*) = count(distinct row_id) = 120000`.

---

## Fraud replay demo

> TODO — replay the card transaction stream at a configurable rate with lag visible.

Covers: producer rate control, at-least-once delivery, dedup on `trans_num`, alerts landing in Postgres,
the synchronous `/score` endpoint sharing the consumer's model, and consumer lag as a graphed number.

```bash
# TODO
```

**Expected output:** TODO — lag curve, alert count, dedup invariant query.

---

## Scaling demo

> TODO — two things under this heading.

1. **Consumer scaling 1 → 3 → 1.** Consumer-group rebalance, pending-entry recovery on scale-down, and
   the dedup invariant holding across both transitions.
2. **Batch backpressure.** Concurrent oversized submissions producing `429 Too Many Requests` with
   `Retry-After` while the API stays healthy.

```bash
# TODO
```

**Expected output:** TODO.

---

## Rolling-deployment demo

> TODO — deploy v2 of both services with zero dropped requests and zero lost events.

Covers: the canary/`auto_revert` rollout for the stateless API, and the graceful-drain strategy for the
stateful consumer (Nomad's default update strategy does not fit a consumer that cannot simply drain
connections).

```bash
# TODO
```

**Expected output:** TODO — `nomad deployment status` successful, load-generator failure count of zero,
event-conservation query.

---

## Observability

> TODO — the dashboard, and the raw PromQL for anyone who does not want to open Grafana.

Three questions the dashboard must answer:

1. **Is it healthy?** — TODO
2. **How far behind is the consumer?** — TODO
3. **What is the batch throughput?** — TODO

| Metric | Service | Meaning |
|---|---|---|
| TODO | | |

**Health check philosophy:** TODO — why `/readyz` checks dependencies and `/healthz` does not.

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
| `infra/nomad/` | Nomad server and client agent configuration |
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
