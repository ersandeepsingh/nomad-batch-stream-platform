#!/usr/bin/env bash
set -Eeuo pipefail

# Asserts that the repository scaffold is intact.
#
# Reports every missing path before exiting, rather than stopping at the first
# one, so that a single run tells you everything that needs fixing.
#
# This checks structure only. It deliberately does not check that anything has
# been implemented: a passing run means the scaffold exists, not that the
# platform works.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

cd "$REPO_ROOT"

failures=0
warnings=0

fail() {
  err "$*"
  failures=$((failures + 1))
}

soft_fail() {
  warn "$*"
  warnings=$((warnings + 1))
}

require_file() {
  [ -f "$1" ] || fail "missing file: $1"
}

require_dir() {
  [ -d "$1" ] || fail "missing directory: $1"
}

require_executable() {
  if [ ! -f "$1" ]; then
    fail "missing file: $1"
  elif [ ! -x "$1" ]; then
    fail "not executable: $1 (run: chmod +x $1)"
  fi
}

# --- planning documents -----------------------------------------------------
#
# These are the highest-weighted artifacts in the project. Losing one silently
# is a real risk, so their existence is asserted rather than assumed.

require_file README.md
require_file ADRs.md
require_file AGENTS.md
require_file DEMO.md
require_file docs/acceptance.md
require_file docs/architecture.md
require_file docs/assumptions.md

# --- agent guardrails -------------------------------------------------------

require_file .cursor/rules/platform-assignment.mdc

# --- command interface and version pins -------------------------------------

require_file Makefile
require_file versions.env

# --- repository configuration -----------------------------------------------

require_file .gitignore
require_file .gitattributes
require_file .editorconfig
require_file .dockerignore

# --- top-level scaffold directories -----------------------------------------

require_dir docs
require_dir scripts
require_dir infra
require_dir services
require_dir ml
require_dir producer
require_dir load
require_dir db
require_dir tests

# --- nested scaffold directories --------------------------------------------

require_dir infra/nomad
require_dir infra/jobs
require_dir infra/traefik
require_dir infra/prometheus
require_dir infra/grafana
require_dir infra/scripts

require_dir services/batch-scorer
require_dir services/fraud-scorer
require_dir services/shared

require_dir ml/artifacts
require_dir ml/fixtures

require_dir db/migrations

require_dir tests/integration
require_dir tests/parity
require_dir tests/failure

# --- validation scripts, which must also be executable ----------------------

require_file scripts/common.sh
require_executable scripts/doctor.sh
require_executable scripts/not-implemented.sh
require_executable scripts/validate-layout.sh
require_executable scripts/validate-pins.sh
require_executable scripts/validate-shell.sh

# --- cluster provisioning ---------------------------------------------------

require_file infra/lima/nomad-cluster.yaml
require_file infra/nomad/server.hcl
require_file infra/nomad/client-1.hcl
require_file infra/nomad/client-2.hcl
require_file infra/nomad/client-3.hcl
require_file infra/nomad/checksums.txt
require_file infra/nomad/systemd/nomad-server.service
require_file infra/nomad/systemd/nomad-client@.service

require_file infra/scripts/cluster-common.sh
require_executable infra/scripts/cluster-up.sh
require_executable infra/scripts/cluster-down.sh
require_executable infra/scripts/cluster-destroy.sh
require_executable infra/scripts/cluster-status.sh
require_executable infra/scripts/provision-vm.sh

# --- machine learning -------------------------------------------------------
#
# Datasets are never committed; model artifacts always are. Both halves of that
# rule are asserted, because either one silently breaking is a problem: a
# committed dataset bloats the repository, and a missing artifact means a clean
# checkout cannot build a working service.

require_file go.mod
require_file ml/requirements.txt
require_file ml/fetch_data.py
require_file ml/train_agnews.py
require_file ml/train_fraud.py
require_file ml/artifacts/agnews.json
require_file ml/artifacts/fraud.json
require_file ml/fixtures/agnews_parity.json
require_file ml/fixtures/fraud_parity.json
require_file services/shared/model/model.go
require_file services/shared/model/tfidf.go
require_file services/shared/model/model_test.go
require_file services/shared/model/fraud.go
require_file services/shared/model/fraud_test.go
require_executable scripts/fetch-data.sh
require_executable scripts/train.sh
require_executable scripts/test.sh
require_file scripts/python-env.sh

if in_git_repo; then
  # A dataset that reached the index would be a real problem: the brief says
  # not to commit them, and they are hundreds of megabytes.
  if git ls-files --error-unmatch data >/dev/null 2>&1; then
    fail 'files under data/ are tracked by Git; datasets must never be committed'
  fi
  if ! git check-ignore -q data/probe 2>/dev/null; then
    fail 'data/ is not git-ignored; a `make data` run would stage the datasets'
  fi

  # Conversely, the model artifacts must NOT be ignored — a clean checkout
  # needs them to build a working service without retraining.
  if git check-ignore -q ml/artifacts/agnews.json 2>/dev/null; then
    fail 'ml/artifacts/agnews.json is git-ignored; model artifacts are meant to be committed'
  fi
fi

# --- platform data layer ----------------------------------------------------

require_file infra/jobs/postgres.nomad.hcl
require_file infra/jobs/redis.nomad.hcl
require_file infra/jobs/db-migrate.nomad.hcl
require_file infra/jobs/traefik.nomad.hcl
require_file infra/jobs/prometheus.nomad.hcl
require_file infra/jobs/grafana.nomad.hcl
require_file infra/jobs/batch-api.nomad.hcl
require_file infra/jobs/batch-worker.nomad.hcl
require_file infra/jobs/fraud-consumer.nomad.hcl
require_file infra/jobs/fraud-producer.nomad.hcl
require_file infra/prometheus/prometheus.yml
require_file infra/grafana/dashboards/platform.json
require_file infra/grafana/provisioning/dashboards/dashboards.yml
require_file services/batch-scorer/Dockerfile
require_file services/fraud-scorer/Dockerfile
require_file services/fraud-scorer/cmd/producer/main.go
require_file services/fraud-scorer/cmd/consumer/main.go
require_executable infra/scripts/build-images.sh
require_executable infra/scripts/stage-replay-data.sh
require_executable infra/scripts/load-ground-truth.sh
require_executable infra/scripts/replay.sh
require_file infra/scripts/run-migrations.sh
require_executable infra/scripts/deploy.sh
require_executable infra/scripts/platform-status.sh
require_executable infra/scripts/demo.sh

# Every migration must be wired into the migration job. HCL2's file() reads
# each .sql explicitly, so adding a migration without adding its template block
# produces a migration that silently never runs — a failure with no error
# message anywhere. Catch it offline instead.
if [ -d db/migrations ] && [ -f infra/jobs/db-migrate.nomad.hcl ]; then
  migration_count=0
  for sql in db/migrations/*.sql; do
    [ -f "$sql" ] || continue
    migration_count=$((migration_count + 1))
    base=$(basename "$sql")
    if ! grep -q "db/migrations/${base}" infra/jobs/db-migrate.nomad.hcl; then
      fail "db/migrations/${base} has no template block in infra/jobs/db-migrate.nomad.hcl; it would never run"
    fi
  done
  if [ "$migration_count" -eq 0 ]; then
    fail 'db/migrations/ contains no .sql files'
  fi
fi

# Conversely, no jobspec may carry a literal credential. The Postgres password
# must come from a Nomad variable at render time.
if [ -d infra/jobs ]; then
  if grep -rInE '(POSTGRES_PASSWORD|PGPASSWORD)[[:space:]]*=[[:space:]]*["'"'"']?[A-Za-z0-9]' infra/jobs >/dev/null 2>&1; then
    fail 'a literal password appears in infra/jobs; it must be read from a Nomad variable'
  fi
fi

# Traefik routes must be discovered, never hand-written. The brief is explicit:
# "Routes are discovered from service registration, not hand-written."
if [ -d infra/traefik ]; then
  if grep -rIlE '^[[:space:]]*(http:|\[http\.routers\]|routers:)' infra/traefik 2>/dev/null | grep -q .; then
    fail 'infra/traefik contains a static route definition; routes must come from Nomad service tags'
  fi
fi

# Traefik v2 tag syntax in a v3 configuration is the failure mode the brief
# names directly. v2 used traefik.frontend.* and traefik.backend.*; both are
# silently ignored by v3, so a route simply never appears with no error.
if [ -d infra/jobs ]; then
  if grep -rInE 'traefik\.(frontend|backend)\.' infra/jobs >/dev/null 2>&1; then
    fail 'Traefik v2 tag syntax (traefik.frontend.* / traefik.backend.*) found in infra/jobs; v3 ignores these silently'
  fi
fi

# Observability: image tags must match the pins, the dashboard must ask
# the three questions the brief names, and scrape opt-in must actually
# be present. Any of these drifting is the "deploys fine and does nothing"
# failure mode — Prometheus would start, scrape nothing useful, and the
# health check would still pass.
if [ -f versions.env ]; then
  pinned_prom=$(sed -n 's/^PROMETHEUS_VERSION=\(.*\)$/\1/p' versions.env | head -n 1)
  pinned_graf=$(sed -n 's/^GRAFANA_VERSION=\(.*\)$/\1/p' versions.env | head -n 1)
  if [ -n "$pinned_prom" ] && ! grep -q "prom/prometheus:v${pinned_prom}" infra/jobs/prometheus.nomad.hcl; then
    fail "prometheus jobspec image does not match PROMETHEUS_VERSION=${pinned_prom}"
  fi
  if [ -n "$pinned_graf" ] && ! grep -q "grafana/grafana:${pinned_graf}" infra/jobs/grafana.nomad.hcl; then
    fail "grafana jobspec image does not match GRAFANA_VERSION=${pinned_graf}"
  fi
fi

if [ -f infra/prometheus/prometheus.yml ]; then
  if ! grep -q 'nomad_sd_configs' infra/prometheus/prometheus.yml; then
    fail 'infra/prometheus/prometheus.yml has no nomad_sd_configs; targets would never be discovered'
  fi
  if ! grep -q 'metrics' infra/prometheus/prometheus.yml; then
    fail 'infra/prometheus/prometheus.yml does not filter on the metrics tag'
  fi
fi

if [ -f infra/grafana/dashboards/platform.json ]; then
  for title in 'Is it healthy?' 'How far behind is the consumer?' 'What is the batch throughput?'; do
    if ! grep -q "$title" infra/grafana/dashboards/platform.json; then
      fail "grafana dashboard is missing the required row title: ${title}"
    fi
  done
fi

for jobspec in infra/jobs/batch-api.nomad.hcl infra/jobs/batch-worker.nomad.hcl \
               infra/jobs/fraud-consumer.nomad.hcl infra/jobs/traefik.nomad.hcl; do
  if [ -f "$jobspec" ] && ! grep -q '"metrics"' "$jobspec"; then
    fail "${jobspec} has no metrics tag; Prometheus Nomad SD would skip it"
  fi
done

# The Nomad archive checksum must exist for the version actually pinned.
# Bumping NOMAD_VERSION without adding checksums would otherwise only surface
# midway through a bring-up.
if [ -f versions.env ] && [ -f infra/nomad/checksums.txt ]; then
  pinned_nomad=$(sed -n 's/^NOMAD_VERSION=\(.*\)$/\1/p' versions.env | head -n 1)
  if [ -n "$pinned_nomad" ]; then
    for arch in arm64 amd64; do
      if ! grep -q "  nomad_${pinned_nomad}_linux_${arch}.zip\$" infra/nomad/checksums.txt; then
        fail "no checksum in infra/nomad/checksums.txt for nomad_${pinned_nomad}_linux_${arch}.zip"
      fi
    done
  fi
fi

# --- the confidential assignment reference must stay out of Git -------------
#
# Only the ignore rule is asserted. The reference file itself is not required
# to exist, so this check passes in CI and on a clone that never received it.

check_ignored() {
  local path="$1"
  if git check-ignore -q "$path"; then
    return 0
  fi
  return 1
}

if in_git_repo; then
  if check_ignored "docs/reference/example-assignment.md"; then
    ok "docs/reference/ is covered by .gitignore"
  else
    fail "docs/reference/ is NOT covered by .gitignore; the confidential assignment could be committed"
  fi

  # The directory in this working tree is spelled `docs/references/` (plural).
  # An ignore rule that only covers the singular spelling would pass the check
  # above while leaving the real file exposed, so both spellings are asserted.
  if check_ignored "docs/references/example-assignment.md"; then
    ok "docs/references/ is covered by .gitignore"
  else
    fail "docs/references/ is NOT covered by .gitignore; the confidential assignment could be committed"
  fi

  # Ignoring a path does not untrack a file that is already in the index.
  # This is a warning rather than a failure because removing it from the index
  # is a deliberate history-affecting decision for a human to make.
  tracked_reference=$(git ls-files -- 'docs/reference/' 'docs/references/' || true)
  if [ -n "$tracked_reference" ]; then
    soft_fail "the assignment reference is still TRACKED by Git despite the ignore rule:"
    while IFS= read -r tracked; do
      [ -n "$tracked" ] || continue
      warn "  ${tracked}"
    done <<EOF
$tracked_reference
EOF
    warn "  ignore rules do not apply to already-tracked files; run: git rm --cached <path>"
  fi
else
  soft_fail "not a Git working tree; skipped the .gitignore coverage checks"
fi

# --- result -----------------------------------------------------------------

if [ "$failures" -ne 0 ]; then
  err "validate-layout: ${failures} problem(s) found"
  exit 1
fi

if [ "$warnings" -ne 0 ]; then
  ok "validate-layout: scaffold is intact (${warnings} warning(s) above)"
else
  ok "validate-layout: scaffold is intact"
fi
