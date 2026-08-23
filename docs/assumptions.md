# Assumptions

Short, factual record of the choices this repository is built on. Reasoning that belongs in a decision
record lives in [`ADRs.md`](../ADRs.md), not here.

---

## Version pins

Every version lives in [`versions.env`](../versions.env), which is the single source of truth. The
Makefile reads it with `include` and the shell scripts read it with `.`; neither duplicates a value.

| Component | Pinned version | Where it runs |
|---|---|---|
| Nomad | `2.0.4` | The four cluster agents inside the Lima guest |
| Traefik | `3.7.7` | Container image |
| PostgreSQL | `17.11` | Container image |
| Redis | `8.6.5` | Container image |
| Prometheus | `3.14.0` | Container image |
| Grafana | `13.2.0` | Container image |
| Go | `1.26.7` | Build toolchain for both services and the producer |
| Python | `3.13.15` | Offline training only |

The Nomad release archive is additionally checksum-pinned in `infra/nomad/checksums.txt`, verified with
`sha256sum -c` during provisioning. Bumping `NOMAD_VERSION` without adding matching checksums fails
`make validate-layout` and, if it somehow got past that, fails the provisioner rather than installing an
unverified binary.

### Why they are fixed

- **Versions are pinned to exact `MAJOR.MINOR.PATCH` values to remove environment drift.** A clean
  checkout should behave the same on any machine and on any day. `latest`, `stable` and `main` break
  that, so `make validate-pins` rejects them along with wildcards and pre-release suffixes.
- **Upgrading a pin requires an explicit, reviewed commit.** A bump is a deliberate change with its own
  justification, never a side effect of unrelated work.
- **Image digests are not pinned yet.** They will be added in the commit that actually introduces
  container images, so each digest can be verified against the tag it claims to be at the moment it is
  introduced. Pinning a digest before there is an image to verify would be recording an unchecked
  constant.
- **Local host tool versions may legitimately differ from the container and VM runtime versions.** The
  pins describe what ships. The host toolchain only has to be close enough to build and drive it, so a
  patch-level difference in the locally installed Go or Python is expected and acceptable. A major
  version difference probably is not. `make doctor` prints the two side by side and labels which is
  which, rather than failing on a mismatch it has no business enforcing.
- **Prometheus and Grafana storage is ephemeral.** Scrape config and the dashboard JSON are
  provisioned from git on every start. Losing the TSDB and Grafana's SQLite on a restart is
  acceptable for a local demo: the three questions the brief asks are about the live system, not
  historical replay. A host volume for either would be a new ADR-004 decision.

### Nomad 2.0.4 specifically

The assignment permits Nomad 1.10+ **or** 2.x, and requires OSS features only. **2.0.4 is selected
because the 1.10 line is no longer a community line.**

Verified against the upstream changelog: `1.10.5` (September 2025) is the last community release of
1.10.x. Every patch after it — `1.10.6` through `1.10.14`, up to July 2026 — is Enterprise-only, whereas
`2.0.0` through `2.0.4` are community releases. Pinning 1.10.5 would mean running an eleven-month-old
build that will never receive another community fix.

`2.0.0` carries no breaking-changes section. It is the renumbering milestone where Nomad moved from
semantic versioning to IBM's Version-Modification-Fix model, not a rewrite, so 1.11.x agent
configuration syntax applies unchanged. This was checked rather than assumed, because differences in
`service` and `check` block syntax across major versions are exactly where generated config goes wrong.

---

## Cluster topology

The cluster is **one Lima VM running four Nomad agents** as systemd services: one server and three
clients. The assignment explicitly permits three clients "even if they sit on one host".

Vagrant was the original plan and was abandoned during implementation. The host is an Apple M1 Pro with
under 10 GB free disk, four Ubuntu VMs did not fit, and Vagrant on Apple Silicon has no good
open-source provider. Full reasoning belongs in ADR-002.

| Agent | node_class | HTTP | RPC | Dynamic ports | CPU | Memory | Host volumes |
|---|---|---|---|---|---|---|---|
| `server-1` | — | 4646 | 4647 | — | — | — | — |
| `client-1` | `data` | 5646 | 5647 | 20000–21999 | 4000 MHz | 2800 MB | `pgdata`, `redisdata`, `replaydata` |
| `client-2` | `compute` | 5656 | 5657 | 22000–23999 | 4000 MHz | 1950 MB | `replaydata` (read-only) |
| `client-3` | `compute` | 5666 | 5667 | 24000–25999 | 4000 MHz | 1950 MB | `replaydata` (read-only) |

### Why capacity is declared rather than fingerprinted

Two independent reasons, both discovered by running the cluster rather than by reading about it:

1. **Nomad cannot fingerprint CPU frequency on arm64.** `/proc/cpuinfo` on ARM has no `MHz` field, only
   `BogoMIPS`, so `cpu.totalcompute` fingerprints as `0`. A client reporting zero compute passes every
   health check, shows as `ready` with healthy drivers, and then fails every single placement with
   "dimension exhausted: cpu". `cpu_total_compute` is therefore load-bearing, not an optimisation.
2. **Three clients share one VM's hardware.** Left to fingerprint, each would independently claim all 4
   cores and all 8 GiB, so the scheduler would believe the cluster had three times the capacity that
   physically exists. The per-client values are explicit slices summing to less than the VM's real
   resources, leaving headroom for the OS, the Docker daemon and the four agents.

If `cpus` or `memory` changes in `infra/lima/nomad-cluster.yaml`, the per-client `cpu_total_compute` and
`memory_total_mb` values must change with it or the scheduler's view drifts from reality.

### Host resource budget

The VM is 4 vCPU / 8 GiB / 20 GiB sparse disk. Observed after a full bring-up on a 16 GB M1 Pro: the VM
consumed roughly 1.5 GB of disk plus about 3 GB of cached Ubuntu image, leaving **around 5 GB free on
the host**. That is enough for the cluster but tight once PostgreSQL, Redis, Traefik, Prometheus and
Grafana images land. `make up` warns below 12 GB free rather than failing, because the disk is sparse
and the threshold is advisory.

## Data layer

- **PostgreSQL and Redis are pinned to `client-1` by their host volume claims**, not by preference. The
  scheduler rejects the compute nodes with `missing compatible host volumes`.
- **`PGDATA` is a subdirectory of the mount** (`/var/lib/postgresql/data/pgdata`). The PostgreSQL image
  refuses to initialise into a non-empty directory, and a host volume mount point is never guaranteed
  to be empty.
- **Redis uses AOF `everysec` with RDB disabled and `maxmemory-policy noeviction`.** Eviction would
  silently drop unconsumed stream entries; refusing writes is a loud failure instead of a silent one.
- **Nomad native SD supports only `tcp` and `http` checks** — `script` checks require Consul. PostgreSQL
  binds its port while still recovering, so its TCP check is weaker than a readiness check. Query-level
  health is asserted by the migration job (`pg_isready` then real SQL) and by `make platform-status`.
- **Migrations run as a batch job, not a `prestart` task.** A prestart task runs once per allocation, so
  three batch workers would migrate three times per deploy. Migration DDL must be idempotent, because
  concurrent runners can re-execute it before finding the version recorded.
- **Migrations are immutable.** A SHA-256 is recorded per version and an edited file aborts the deploy.
- **The PostgreSQL password lives in the `nomad/jobs` Nomad variable.** Generated inside the guest,
  never echoed, never written to a host file, never passed as a command-line argument. ACLs are
  disabled, so the shared path is a convention rather than an enforced boundary.

## Ingress

- **No static route file exists.** Every Traefik route comes from Nomad service tags.
  `make validate-layout` fails if a route file appears, and rejects Traefik v2 `traefik.frontend.*`
  syntax, which v3 ignores silently.
- **`providers.nomad.exposedByDefault` is set to `false`.** It defaults to **true**, which would publish
  a route for every registered service including PostgreSQL and Redis.
- **The admin entrypoint must be named `traefik`.** `--api.insecure=true` serves the dashboard on an
  entrypoint of exactly that name, creating it at `:8080` if absent. Any other name leaves the dashboard
  on an unpublished port while health checks still pass.
- **Traefik uses `network_mode = "host"`.** Nomad's docker driver publishes on the node's own IP, and
  Lima only forwards `0.0.0.0` listeners, so without host networking the ingress is unreachable from
  the host despite working inside the VM.
- **Lima forwards only `:80` and `:8081`,** with a catch-all `ignore` rule. Allocation ports are never
  forwarded, so Traefik is the only route in from the host. This is enforced at the VM boundary, not by
  the cluster.

## Command interface

- `make` is the only entry point. Every operation the project supports is a target, so there is one
  place to look and one thing to document.
- **Reserved targets fail with exit status 2** rather than returning 0. A placeholder that succeeded
  would let `make deploy` or `make test` read as passing in a terminal transcript, which is a worse
  failure mode than the target not existing.
- `make validate` runs entirely offline: no network, no cluster, no Docker daemon, and no modification
  to the repository.
- **`make up` is idempotent.** Re-running it against a live cluster re-stages configuration and
  converges rather than duplicating, which makes it safe to re-run after a partial failure. Measured at
  about 3 seconds against an already-running cluster.
- **`make cluster-status` is an assertion, not a report.** It exits non-zero when the cluster is not the
  expected shape, so it can stand as evidence in a demo transcript rather than something a human
  eyeballs.
- `down`, `clean` and `destroy` are kept semantically distinct. `down` stops the cluster and leaves
  durable data alone, `clean` removes generated build output only, and `destroy` deletes the VM and
  every byte of state in it. `destroy` requires typed confirmation unless `FORCE=1`.

## Portability

- **Bash 3.2 is the compatibility target**, because that is what macOS ships. No associative arrays, no
  `mapfile`/`readarray`, no `${var,,}`, and no GNU-only command flags where a portable form exists.
- **macOS ships GNU Make 3.81**, which predates `.SHELLFLAGS` (GNU Make 3.82) and silently ignores it.
  The `Makefile` declares `.SHELLFLAGS` for newer Make, but nothing depends on it: every recipe line is
  a single command delegating to a script that sets its own `set -Eeuo pipefail`, so failures are caught
  by Make's per-line exit-status check on either version.
- `LC_ALL`, `LANG` and `TZ` are exported as `C`/`C`/`UTC` from the Makefile so that sorting and date
  formatting do not vary between machines.

## Repository contents

- **Datasets are never committed.** `data/` is git-ignored and populated only by `make data`.
- **JSON model artifacts are committed** under `ml/artifacts/`, and that directory is deliberately not
  ignored.
- **The confidential assignment reference is git-ignored.** Both `docs/reference/` and `docs/references/`
  are covered, and `make validate-layout` asserts it.
