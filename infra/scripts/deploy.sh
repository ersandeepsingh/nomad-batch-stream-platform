#!/usr/bin/env bash
set -Eeuo pipefail

# Deploys the platform data layer onto the running cluster.
#
# Order matters and is enforced rather than assumed:
#   1. seed secrets into Nomad variables (only if absent)
#   2. PostgreSQL, then wait until its service check is actually passing
#   3. Redis, likewise
#   4. schema migrations as a batch job, and fail the deploy if they fail
#
# Idempotent: re-running deploys the same jobs, and the migration runner skips
# anything already applied.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

GUEST_DEPLOY_DIR="/tmp/nomad-deploy"

# Shared variable path. Nomad's default workload-identity policy lets every
# task read `nomad/jobs`, which is what allows PostgreSQL and the migration
# job to share one credential without duplicating the secret per job. ACLs are
# disabled on this cluster, so this is a convention rather than an enforced
# boundary; the path is chosen so that enabling ACLs later needs a policy, not
# a re-layout.
VAR_PATH="nomad/jobs"

require_cluster() {
  require_limactl
  instance_exists || die "cluster does not exist. Run: make up"
  [ "$(instance_status)" = "Running" ] || die "cluster is not running. Run: make up"
  nomad_api /v1/status/leader >/dev/null 2>&1 || die "Nomad has no leader. Run: make up"
}

# --- 1. secrets -------------------------------------------------------------
#
# Generated in the guest, written straight into a Nomad variable, and never
# echoed. The value exists in exactly two places: Nomad's encrypted variable
# store and the rendered secrets file inside each task's private directory.

seed_secrets() {
  heading 'Secrets'

  if in_guest nomad var get -out=json "$VAR_PATH" 2>/dev/null | grep -q '"postgres_password"'; then
    ok "postgres_password already present in Nomad variable ${VAR_PATH}"
    return 0
  fi

  info "generating a postgres password into Nomad variable ${VAR_PATH}"
  in_guest bash -c '
    set -euo pipefail
    export NOMAD_ADDR=http://127.0.0.1:4646
    pw=$(head -c 32 /dev/urandom | base64 | tr -d "/+=" | head -c 32)
    nomad var put -force -out=none '"$VAR_PATH"' postgres_password="$pw" >/dev/null
  '
  ok 'password generated and stored; it was never printed'
}

# --- 2. staging -------------------------------------------------------------
#
# The repo's directory structure is preserved in the guest so that the HCL2
# file() calls in db-migrate.nomad.hcl resolve identically to how they read in
# the repository.

stage_deploy_files() {
  heading 'Staging jobspecs and migrations'

  in_guest rm -rf "$GUEST_DEPLOY_DIR"
  in_guest mkdir -p "${GUEST_DEPLOY_DIR}/infra/jobs" \
                    "${GUEST_DEPLOY_DIR}/infra/scripts" \
                    "${GUEST_DEPLOY_DIR}/infra/prometheus" \
                    "${GUEST_DEPLOY_DIR}/infra/grafana/dashboards" \
                    "${GUEST_DEPLOY_DIR}/infra/grafana/provisioning/dashboards" \
                    "${GUEST_DEPLOY_DIR}/db/migrations"

  limactl copy "${REPO_ROOT}/infra/jobs/"*.nomad.hcl \
    "${LIMA_INSTANCE}:${GUEST_DEPLOY_DIR}/infra/jobs/"

  limactl copy "${REPO_ROOT}/infra/scripts/run-migrations.sh" \
    "${LIMA_INSTANCE}:${GUEST_DEPLOY_DIR}/infra/scripts/"

  limactl copy "${REPO_ROOT}/infra/prometheus/prometheus.yml" \
    "${LIMA_INSTANCE}:${GUEST_DEPLOY_DIR}/infra/prometheus/"

  limactl copy "${REPO_ROOT}/infra/grafana/dashboards/platform.json" \
    "${LIMA_INSTANCE}:${GUEST_DEPLOY_DIR}/infra/grafana/dashboards/"

  limactl copy "${REPO_ROOT}/infra/grafana/provisioning/dashboards/dashboards.yml" \
    "${LIMA_INSTANCE}:${GUEST_DEPLOY_DIR}/infra/grafana/provisioning/dashboards/"

  limactl copy "${REPO_ROOT}/db/migrations/"*.sql \
    "${LIMA_INSTANCE}:${GUEST_DEPLOY_DIR}/db/migrations/"

  ok 'staged'
}

# --- 3. job submission ------------------------------------------------------

run_job() {
  local name="$1"
  shift

  # Plain string, not an array. Bash 3.2 — the macOS version this project
  # targets — treats "${arr[*]}" on an empty array as an unbound variable
  # under `set -u`, so the array form fails on exactly the jobs that take no
  # extra flags.
  local extra="$*"

  info "submitting ${name}"
  in_guest bash -c "
    set -euo pipefail
    export NOMAD_ADDR=http://127.0.0.1:4646
    cd '${GUEST_DEPLOY_DIR}/infra/jobs'
    nomad job run -detach ${extra} '${name}.nomad.hcl'
  " >/dev/null
}

# The service jobs need the image tag `make build` produced. Deploying them
# without a built image would fail at pull time with a confusing error, so
# they are skipped with an explicit message instead.
image_tag() {
  [ -f "${REPO_ROOT}/.tmp-image-tag" ] || return 1
  tr -d '[:space:]' < "${REPO_ROOT}/.tmp-image-tag"
}

deploy_services() {
  local tag
  if ! tag=$(image_tag) || [ -z "$tag" ]; then
    heading 'Services'
    warn 'no image tag found; skipping batch-api and batch-worker'
    warn 'run `make build` first to deploy the services'
    return 0
  fi

  if ! in_guest sudo docker image inspect "batch-scorer:${tag}" >/dev/null 2>&1; then
    heading 'Services'
    warn "image batch-scorer:${tag} is not present in the cluster; run \`make build\`"
    return 0
  fi

  heading "Batch scorer (image batch-scorer:${tag})"
  run_job batch-api "-var=image_tag=${tag}"
  wait_for_service_health batch-api 180

  run_job batch-worker "-var=image_tag=${tag}"
  wait_for_service_health batch-worker 180

  if ! in_guest sudo docker image inspect "fraud-scorer:${tag}" >/dev/null 2>&1; then
    warn "image fraud-scorer:${tag} is not present; skipping the fraud services"
    return 0
  fi

  heading "Fraud scorer (image fraud-scorer:${tag})"
  run_job fraud-consumer "-var=image_tag=${tag}"
  wait_for_service_health fraud-consumer 180

  # The producer is parameterized: registering it makes it dispatchable, it
  # does not start a replay. Replays are triggered explicitly with
  # `nomad job dispatch`.
  run_job fraud-producer "-var=image_tag=${tag}"
  ok 'fraud-producer registered (dispatch it to start a replay)'
}

# Wait until every check on a service job reports success. Waiting on
# allocation status alone would only prove the container started, which for a
# database is not the same as being usable.
wait_for_service_health() {
  local job="$1" timeout="${2:-180}" deadline status

  deadline=$(( $(date +%s) + timeout ))

  while :; do
    status=$(in_guest bash -c "
      export NOMAD_ADDR=http://127.0.0.1:4646
      curl -fsS \"\$NOMAD_ADDR/v1/job/${job}/allocations\" 2>/dev/null
    " | jq -r '
      [ .[] | select(.ClientStatus == "running") ] as $running
      | if ($running | length) == 0 then "no-running-alloc"
        else
          ( [ $running[].TaskStates // {} ] | length ) as $n
          | ( [ $running[] | (.TaskStates // {}) | to_entries[] | select(.value.State != "running") ] | length ) as $notready
          | if $notready > 0 then "tasks-starting" else "running" end
        end' 2>/dev/null || printf 'unknown')

    if [ "$status" = "running" ]; then
      # Allocation is up; now require the service checks themselves to pass.
      local checks
      checks=$(in_guest bash -c "
        export NOMAD_ADDR=http://127.0.0.1:4646
        alloc=\$(curl -fsS \"\$NOMAD_ADDR/v1/job/${job}/allocations\" | jq -r '[.[] | select(.ClientStatus==\"running\")][0].ID')
        [ -n \"\$alloc\" ] && curl -fsS \"\$NOMAD_ADDR/v1/client/allocation/\$alloc/checks\" 2>/dev/null
      " 2>/dev/null || printf '{}')

      local total failing
      total=$(printf '%s' "$checks" | jq -r 'if type == "object" then (to_entries | length) else 0 end' 2>/dev/null || printf 0)
      failing=$(printf '%s' "$checks" | jq -r 'if type == "object" then ([to_entries[] | select(.value.Status != "success")] | length) else 1 end' 2>/dev/null || printf 1)

      if [ "$total" -gt 0 ] && [ "$failing" -eq 0 ]; then
        ok "${job}: ${total} check(s) passing"
        return 0
      fi
    fi

    if [ "$(date +%s)" -ge "$deadline" ]; then
      err "${job} did not become healthy within ${timeout}s (last state: ${status})"
      in_guest bash -c "
        export NOMAD_ADDR=http://127.0.0.1:4646
        nomad job status '${job}' 2>&1 | tail -25
      " >&2 || true
      return 1
    fi

    sleep 3
  done
}

# --- 4. migrations ----------------------------------------------------------
#
# The migration job's exit status is the deploy's exit status. A migration
# that fails must not leave a deploy looking successful.

run_migrations() {
  heading 'Schema migrations'

  # Purge any previous run first.
  #
  # This is not tidiness. Without it, polling for "the newest allocation" races
  # the scheduler: between submitting the job and the new allocation appearing,
  # the newest allocation is the PREVIOUS run's, which is already `complete`.
  # The deploy would then report success immediately, print the previous run's
  # logs, and never wait for the migration that actually mattered — a deploy
  # that passes while doing nothing.
  #
  # Purging leaves exactly one allocation to wait on, so "complete" can only
  # mean this run.
  in_guest bash -c '
    export NOMAD_ADDR=http://127.0.0.1:4646
    nomad job stop -purge -detach db-migrate >/dev/null 2>&1 || true
  ' || true

  # Confirm the purge landed before submitting, so the wait below cannot see a
  # stale allocation.
  local gone deadline
  deadline=$(( $(date +%s) + 60 ))
  while :; do
    gone=$(in_guest bash -c '
      export NOMAD_ADDR=http://127.0.0.1:4646
      curl -fsS "$NOMAD_ADDR/v1/job/db-migrate/allocations" 2>/dev/null || echo "[]"
    ' | jq -r 'length' 2>/dev/null || printf '0')
    [ "${gone:-0}" -eq 0 ] && break
    if [ "$(date +%s)" -ge "$deadline" ]; then
      die 'could not purge the previous db-migrate job; refusing to run in case a stale allocation masks the result'
    fi
    sleep 2
  done

  run_job db-migrate

  local status
  deadline=$(( $(date +%s) + 180 ))

  while :; do
    status=$(in_guest bash -c '
      export NOMAD_ADDR=http://127.0.0.1:4646
      curl -fsS "$NOMAD_ADDR/v1/job/db-migrate/allocations" 2>/dev/null || echo "[]"
    ' | jq -r 'if length == 0 then "no-alloc" else (sort_by(.CreateTime) | last | .ClientStatus) end' 2>/dev/null || printf 'no-alloc')

    case "$status" in
      complete)
        ok 'migrations completed'
        break
        ;;
      failed)
        err 'migration job failed'
        show_migration_logs
        return 1
        ;;
    esac

    if [ "$(date +%s)" -ge "$deadline" ]; then
      err "migration job did not finish within 180s (last status: ${status})"
      show_migration_logs
      return 1
    fi

    sleep 3
  done

  show_migration_logs
}

show_migration_logs() {
  info ''
  in_guest bash -c '
    export NOMAD_ADDR=http://127.0.0.1:4646
    alloc=$(curl -fsS "$NOMAD_ADDR/v1/job/db-migrate/allocations" | jq -r "sort_by(.CreateTime) | last | .ID // empty")
    [ -n "$alloc" ] && nomad alloc logs "$alloc" 2>/dev/null | sed "s/^/  /"
  ' || true
}

main() {
  require_cluster

  seed_secrets
  stage_deploy_files

  heading 'PostgreSQL'
  run_job postgres
  wait_for_service_health postgres 240

  heading 'Redis'
  run_job redis
  wait_for_service_health redis 120

  heading 'Traefik'
  run_job traefik
  wait_for_service_health traefik 120

  # Prometheus first, then Grafana. Grafana's datasource template blocks
  # on the prometheus service; submitting them in the other order leaves
  # Grafana waiting on a service that has not been registered yet, and
  # the first-image pull of both is the long pole of a clean deploy.
  heading 'Observability'
  run_job prometheus
  wait_for_service_health prometheus 360

  run_job grafana
  wait_for_service_health grafana 360

  # Migrations run before the services start, so the schema is always at
  # least as new as the code that depends on it.
  run_migrations

  deploy_services

  heading 'Deployed'
  "${script_dir}/platform-status.sh"
}

main "$@"
