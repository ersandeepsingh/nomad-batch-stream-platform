# Assumptions

Short, factual record of the choices this repository is built on. Reasoning that belongs in a decision
record lives in [`ADRs.md`](../ADRs.md), not here.

---

## Version pins

Every version lives in [`versions.env`](../versions.env), which is the single source of truth. The
Makefile reads it with `include` and the shell scripts read it with `.`; neither duplicates a value.

| Component | Pinned version | Where it runs |
|---|---|---|
| Nomad | `1.10.5` | Host CLI and the cluster agents |
| Traefik | `3.7.7` | Container image |
| PostgreSQL | `17.11` | Container image |
| Redis | `8.6.5` | Container image |
| Go | `1.26.7` | Build toolchain for both services and the producer |
| Python | `3.13.15` | Offline training only |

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
- **Prometheus and Grafana are not pinned yet.** They are not referenced by anything in the repository
  at this point, and an unused pin is a value nobody checks. They will be added when the observability
  jobs are.

### Nomad 1.10.5 specifically

The assignment permits Nomad 1.10+ or 2.x. **1.10.5 is deliberately selected rather than adopting 2.x
immediately**, and the choice should be reviewed rather than inherited — see the note in ADR-002.

The pin has not been verified against upstream release listings, because this milestone is required to
run entirely offline. Confirming that each pinned version exists and is the intended patch release is an
open item.

---

## Command interface

- `make` is the only entry point. Every operation the project supports is a target, so there is one
  place to look and one thing to document.
- **Reserved targets fail with exit status 2** rather than returning 0. A placeholder that succeeded
  would let `make deploy` or `make test` read as passing in a terminal transcript, which is a worse
  failure mode than the target not existing.
- `make validate` runs entirely offline: no network, no cluster, no Docker daemon, and no modification
  to the repository.
- `down`, `clean` and `destroy` are kept semantically distinct. `down` stops workloads and leaves
  durable data alone, `clean` removes generated build output only, and `destroy` discards the
  environment and its state.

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
