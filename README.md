# nomad-batch-stream-platform

A HashiCorp Nomad platform running two ML services with deliberately different runtime shapes: a batch
bulk-scoring API (`batch-scorer`) and a streaming classifier (`fraud-scorer`). The models are trivial by
design. The system around them — placement, service discovery, durable state, failure handling,
backpressure, rollouts and observability — is the point.

> **Status: Part 1 of the assignment is complete.** `make up` brings up a real Nomad 2.0.4 cluster —
> one server and three client agents with distinct node classes, capacity slices and host volumes.
> `make deploy` puts PostgreSQL 17.11, Redis 8.6.5 and Traefik 3.7.7 on it: the datastores pinned to
> the data node by their host volumes, the password in a Nomad variable, schema migrations running as a
> deployment step, and ingress routes discovered from service tags with no static route file anywhere.
> `make cluster-status` and `make platform-status` assert all of it and exit non-zero when it is wrong.
>
> Not built yet: the two services, the producer, and observability. Those sections below are still
> skeletons marked `TODO`. Requirement tracking is in [`docs/acceptance.md`](docs/acceptance.md);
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
| `make up` | Implemented | Bring up the Nomad cluster: 1 server + 3 clients in a Lima VM. Idempotent. |
| `make cluster-status` | Implemented | Assert the cluster shape. Exits non-zero if it is wrong. |
| `make vm-shell` | Implemented | Open a shell inside the cluster VM. |
| `make down` | Implemented | Stop the cluster. Durable data survives. |
| `make destroy` | Implemented | Delete the VM and all its state. Prompts unless `FORCE=1`. |
| `make deploy` | Implemented | Deploy PostgreSQL and Redis, then run schema migrations. Idempotent. |
| `make platform-status` | Implemented | Assert the data layer works. Exits non-zero if it does not. |
| `make data` | Implemented | Download the datasets into `data/`. Never committed; refuses to run if `data/` is not ignored. |
| `make train` | Implemented | Train the model and export the committed JSON artifact plus parity fixture. |
| `make test` | Implemented | `go vet` plus the tests. Parity against scikit-learn is the important one. |
| `make build` | **Reserved** | Build the service and producer artifacts. |
| `make demo` | **Reserved** | Run the documented end-to-end demonstration. |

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
| Static host volumes | `pgdata`, `redisdata` | `client-1` only | **Yes** |
| PostgreSQL 17.11 | Batch job queue, batch results, fraud alerts, ground truth | `client-1` (host volume) | **Yes** |
| Redis 8.6.5 | Transaction event stream + consumer group | `client-1` (host volume) | **Yes** |
| Schema migrations | Forward-only SQL, run as a deployment step | compute node | **Yes** |
| Traefik 3.7.7 | Sole ingress; routes from the Nomad provider | `client-1` | **Yes** |
| `batch-scorer` API | Accepts jobs, reports status, serves results | compute nodes | No |
| `batch-scorer` workers | Drain the Postgres queue and score chunks | compute nodes | No |
| `fraud-producer` | Replays the card dataset at a configurable rate | compute nodes | No |
| `fraud-consumer` | Consumer group member + synchronous `/score` endpoint | compute nodes | No |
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

The cluster half of this sequence works today. The rest is still reserved and exits non-zero.

```bash
git clone <repo-url>
cd nomad-batch-stream-platform

make doctor          # check the local toolchain
make validate        # offline scaffold and pin checks
make up              # bring up the Nomad cluster  (~2 min cold, ~3 s warm)
make cluster-status  # assert the cluster shape
make deploy          # PostgreSQL + Redis + schema migrations  (~50 s cold, ~10 s warm)
make platform-status # assert the data layer works

make data            # RESERVED — download the datasets into ./data
make train           # RESERVED — fit both models into ./ml/artifacts
make demo            # RESERVED — the end-to-end demonstration
```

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
