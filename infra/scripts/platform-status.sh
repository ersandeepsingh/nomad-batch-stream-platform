#!/usr/bin/env bash
set -Eeuo pipefail

# Asserts that the deployed data layer is actually working.
#
# Like cluster-status.sh, this is an assertion rather than a report: it exits
# non-zero when something is wrong, so it can stand as evidence in a demo
# transcript.
#
# It checks the things that could be silently wrong:
#   - PostgreSQL and Redis placed on the data node, not just running somewhere
#   - both registered in Nomad native service discovery
#   - PostgreSQL actually answers a query, not merely accepts a TCP connection
#   - Redis actually answers PING, and has AOF persistence enabled
#   - every expected table exists and every migration is recorded
#   - no credential is readable from the jobspecs in git

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

require_limactl
command -v jq >/dev/null 2>&1 || die 'jq is required on the host. Run `make doctor`.'

instance_exists || die "cluster does not exist. Run: make up"
[ "$(instance_status)" = "Running" ] || die "cluster is not running. Run: make up"

failures=0
fail() {
  err "$*"
  failures=$((failures + 1))
}

EXPECTED_TABLES="batch_chunks batch_items batch_jobs fraud_alerts ground_truth processed_transactions schema_migrations"
EXPECTED_MIGRATIONS="001_batch 002_fraud"

# Traefik's API, through the Lima port forward.
TRAEFIK_API="http://127.0.0.1:8081"

# --- placement --------------------------------------------------------------

heading 'Job placement'
printf '  %-12s %-10s %-10s %s\n' 'JOB' 'STATUS' 'NODE' 'NODE CLASS'

nodes_json=$(nomad_api /v1/nodes 2>/dev/null || printf '[]')

for job in postgres redis traefik prometheus grafana; do
  allocs=$(nomad_api "/v1/job/${job}/allocations" 2>/dev/null || printf '[]')
  row=$(printf '%s' "$allocs" | jq -r '[.[] | select(.ClientStatus == "running")][0] // empty | "\(.ClientStatus)\t\(.NodeName)"' 2>/dev/null || true)

  if [ -z "$row" ]; then
    printf '  %-12s %-10s %-10s %s\n' "$job" 'MISSING' '-' '-'
    fail "${job} has no running allocation"
    continue
  fi

  status=$(printf '%s' "$row" | cut -f1)
  node=$(printf '%s' "$row" | cut -f2)
  class=$(printf '%s' "$nodes_json" | jq -r --arg n "$node" '.[] | select(.Name == $n) | .NodeClass' 2>/dev/null || printf '?')

  printf '  %-12s %-10s %-10s %s\n' "$job" "$status" "$node" "$class"

  # Datastores are pinned by host volume; Traefik / Prometheus / Grafana
  # by node.class. Either way they belong only on the data node.
  if [ "$class" != "data" ]; then
    fail "${job} is on a '${class}' node; it must be pinned to the data node"
  fi
done

# --- service discovery ------------------------------------------------------
#
# Registration in Nomad native SD is what every consumer depends on to find
# these. ADR-003 chose Nomad SD over Consul; this is that choice working.

heading 'Nomad native service discovery'
services=$(nomad_api /v1/services 2>/dev/null || printf '[]')
registered=$(printf '%s' "$services" | jq -r '[.[].Services // []] | flatten | .[].ServiceName' 2>/dev/null | sort -u || true)

for svc in postgres redis traefik prometheus grafana; do
  if printf '%s\n' "$registered" | grep -qx "$svc"; then
    addr=$(nomad_api "/v1/service/${svc}" 2>/dev/null | jq -r '.[0] | "\(.Address):\(.Port)"' 2>/dev/null || printf '?')
    ok "${svc} registered at ${addr}"
  else
    fail "${svc} is not registered in Nomad service discovery"
  fi
done

# --- ingress ----------------------------------------------------------------
#
# Part 1.2 requires Traefik to be the single ingress with routes discovered
# from service registration rather than hand-written. Three things are asserted
# here, each of which could be silently wrong.

heading 'Traefik ingress'

overview=$(curl -fsS -m 5 "${TRAEFIK_API}/api/overview" 2>/dev/null || printf '')

if [ -z "$overview" ]; then
  fail "Traefik API is not reachable at ${TRAEFIK_API} (is the Lima port forward up?)"
else
  # 1. The Nomad provider is actually connected. Traefik starts and serves
  #    /ping perfectly happily with a provider that never connected, so the
  #    health check alone proves nothing about discovery working.
  providers=$(printf '%s' "$overview" | jq -r '(.providers // []) | join(",")' 2>/dev/null || printf '')
  if printf '%s' "$providers" | grep -qi nomad; then
    ok "Nomad provider connected (providers: ${providers})"
  else
    fail "Traefik has no Nomad provider (providers: ${providers:-none}); routes would never be discovered"
  fi

  # 2. Nothing is exposed that should not be.
  #
  #    `providers.nomad.exposedByDefault` defaults to TRUE. Left alone, Traefik
  #    publishes an HTTP route for every registered Nomad service — including
  #    postgres and redis, putting the database behind the public entrypoint.
  #    The jobspec sets it to false; this asserts that it took effect.
  routers=$(curl -fsS -m 5 "${TRAEFIK_API}/api/http/routers" 2>/dev/null || printf '[]')
  leaked=$(printf '%s' "$routers" | jq -r '[.[] | select(.name | test("postgres|redis"))] | length' 2>/dev/null || printf '0')

  if [ "${leaked:-0}" -eq 0 ]; then
    ok 'no ingress route exists for postgres or redis'
  else
    fail "${leaked} datastore(s) are exposed through the public ingress; check providers.nomad.exposedByDefault"
  fi

  discovered=$(printf '%s' "$routers" | jq -r '[.[] | select(.provider == "nomad")] | length' 2>/dev/null || printf '0')
  info "  routes discovered from service tags: ${discovered}"
fi

# 3. No hand-written routes anywhere. The brief is explicit that routes must be
#    "discovered from service registration, not hand-written", so the absence
#    of a static route file is a requirement rather than a stylistic choice.
if grep -rIlE '^\s*(http:|\[http\.routers\]|routers:)' "${REPO_ROOT}/infra/traefik" 2>/dev/null | grep -q .; then
  fail 'a static Traefik route file exists in infra/traefik; routes must come from service tags'
else
  ok 'no static route file: every route comes from Nomad service tags'
fi

# --- PostgreSQL actually answers a query ------------------------------------
#
# The Nomad check on PostgreSQL is TCP-only, because Nomad SD does not support
# script checks. TCP proves the port is open; PostgreSQL opens its port while
# still recovering. This runs real SQL, which is the difference between "the
# process is up" and "the database works".

heading 'PostgreSQL'
pg_probe=$(in_guest bash -c '
  set -euo pipefail
  export NOMAD_ADDR=http://127.0.0.1:4646
  pw=$(nomad var get -item=postgres_password nomad/jobs 2>/dev/null)
  addr=$(curl -fsS "$NOMAD_ADDR/v1/service/postgres" | jq -r ".[0].Address")
  port=$(curl -fsS "$NOMAD_ADDR/v1/service/postgres" | jq -r ".[0].Port")
  alloc=$(curl -fsS "$NOMAD_ADDR/v1/job/postgres/allocations" | jq -r "[.[] | select(.ClientStatus==\"running\")][0].ID")
  sudo docker exec "$(sudo docker ps --filter "name=postgres" --format "{{.Names}}" | head -n1)" \
    env PGPASSWORD="$pw" psql -tAq -h 127.0.0.1 -p 5432 -U platform -d platform \
    -c "SELECT version();" 2>/dev/null | head -n1
' 2>/dev/null || true)

if [ -n "$pg_probe" ]; then
  ok "answers SQL: $(printf '%s' "$pg_probe" | cut -c1-60)"
else
  fail 'PostgreSQL did not answer a SELECT; a TCP check alone would not have caught this'
fi

# --- schema -----------------------------------------------------------------

heading 'Schema'
tables=$(in_guest bash -c '
  set -euo pipefail
  export NOMAD_ADDR=http://127.0.0.1:4646
  pw=$(nomad var get -item=postgres_password nomad/jobs 2>/dev/null)
  sudo docker exec "$(sudo docker ps --filter "name=postgres" --format "{{.Names}}" | head -n1)" \
    env PGPASSWORD="$pw" psql -tAq -h 127.0.0.1 -p 5432 -U platform -d platform \
    -c "SELECT tablename FROM pg_tables WHERE schemaname = '"'"'public'"'"' ORDER BY tablename;" 2>/dev/null
' 2>/dev/null || true)

for t in $EXPECTED_TABLES; do
  if printf '%s\n' "$tables" | grep -qx "$t"; then
    ok "table ${t}"
  else
    fail "missing table ${t}"
  fi
done

applied=$(in_guest bash -c '
  set -euo pipefail
  export NOMAD_ADDR=http://127.0.0.1:4646
  pw=$(nomad var get -item=postgres_password nomad/jobs 2>/dev/null)
  sudo docker exec "$(sudo docker ps --filter "name=postgres" --format "{{.Names}}" | head -n1)" \
    env PGPASSWORD="$pw" psql -tAq -h 127.0.0.1 -p 5432 -U platform -d platform \
    -c "SELECT version FROM schema_migrations ORDER BY version;" 2>/dev/null
' 2>/dev/null || true)

for m in $EXPECTED_MIGRATIONS; do
  if printf '%s\n' "$applied" | grep -qx "$m"; then
    ok "migration ${m} applied"
  else
    fail "migration ${m} is not recorded as applied"
  fi
done

# --- Redis ------------------------------------------------------------------

heading 'Redis'
redis_probe=$(in_guest bash -c '
  sudo docker exec "$(sudo docker ps --filter "name=redis" --format "{{.Names}}" | head -n1)" \
    redis-cli PING 2>/dev/null
' 2>/dev/null || true)

if [ "$(printf '%s' "$redis_probe" | tr -d '[:space:]')" = "PONG" ]; then
  ok 'answers PING'
else
  fail 'Redis did not answer PING'
fi

aof=$(in_guest bash -c '
  sudo docker exec "$(sudo docker ps --filter "name=redis" --format "{{.Names}}" | head -n1)" \
    redis-cli CONFIG GET appendonly 2>/dev/null | tail -n1
' 2>/dev/null || true)

if [ "$(printf '%s' "$aof" | tr -d '[:space:]')" = "yes" ]; then
  ok 'AOF persistence enabled'
else
  fail "AOF persistence is '${aof:-unknown}'; un-acked stream entries would not survive a restart"
fi

# --- secrets stayed out of git ----------------------------------------------

heading 'Secrets'
if in_guest nomad var get -out=json nomad/jobs 2>/dev/null | grep -q postgres_password; then
  ok 'postgres password is stored in a Nomad variable'
else
  fail 'postgres password is not in the expected Nomad variable'
fi

if grep -rInE '(POSTGRES_PASSWORD|PGPASSWORD)[[:space:]]*=[[:space:]]*["'"'"']?[A-Za-z0-9]' \
     "${REPO_ROOT}/infra/jobs" >/dev/null 2>&1; then
  fail 'a literal password appears in infra/jobs — it must come from a Nomad variable'
else
  ok 'no literal password in any jobspec'
fi

# --- batch scorer -----------------------------------------------------------
#
# Skipped rather than failed when the services are not deployed, so this script
# stays useful on a data-layer-only cluster.

heading 'Batch scorer'

api_allocs=$(nomad_api /v1/job/batch-api/allocations 2>/dev/null || printf '[]')
api_running=$(printf '%s' "$api_allocs" | jq -r '[.[] | select(.ClientStatus=="running")] | length' 2>/dev/null || printf '0')

if [ "${api_running:-0}" -eq 0 ]; then
  note 'batch-api is not deployed; run `make build && make deploy`'
else
  ok "batch-api: ${api_running} allocation(s) running"

  worker_running=$(nomad_api /v1/job/batch-worker/allocations 2>/dev/null \
    | jq -r '[.[] | select(.ClientStatus=="running")] | length' 2>/dev/null || printf '0')
  if [ "${worker_running:-0}" -ge 1 ]; then
    ok "batch-worker: ${worker_running} allocation(s) running"
  else
    fail 'batch-worker has no running allocations; nothing would drain the queue'
  fi

  # Stateless services must not be on the data node — it is already carrying
  # PostgreSQL, Redis, Traefik and the ingress.
  misplaced=$(printf '%s' "$api_allocs" | jq -r --argjson nodes "$nodes_json" \
    '[.[] | select(.ClientStatus=="running") | .NodeName] as $names
     | [$nodes[] | select(.NodeClass=="data") | .Name] as $data
     | [$names[] | select(. as $n | $data | index($n))] | length' 2>/dev/null || printf '0')
  if [ "${misplaced:-0}" -eq 0 ]; then
    ok 'batch services are on compute nodes only'
  else
    fail "${misplaced} batch-api allocation(s) landed on the data node"
  fi

  # The route must come from service tags, and it must actually answer.
  if curl -fsS -m 5 "${TRAEFIK_API}/api/http/routers" 2>/dev/null \
       | jq -e '.[] | select(.name | startswith("batch@"))' >/dev/null 2>&1; then
    ok 'batch route discovered by Traefik from service tags'
  else
    fail 'no batch route in Traefik; the service tags are not being discovered'
  fi

  # End-to-end through the ingress, not against the allocation directly.
  code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:8080/batch/readyz 2>/dev/null || printf '000')
  if [ "$code" = "200" ]; then
    ok 'batch-api /readyz answers 200 through Traefik'
  else
    fail "batch-api /readyz through Traefik returned ${code}"
  fi

  # The model must actually be loaded in the workers, and its version must be
  # visible as a metric. A worker with no model would pass a naive liveness
  # check and then fail every chunk.
  worker_addr=$(nomad_api /v1/service/batch-worker 2>/dev/null | jq -r '.[0] | "\(.Address):\(.Port)"' 2>/dev/null || true)
  if [ -n "$worker_addr" ] && [ "$worker_addr" != "null:null" ]; then
    model_line=$(in_guest curl -fsS "http://${worker_addr}/metrics" 2>/dev/null | grep '^model_info' | head -n 1 || true)
    if printf '%s' "$model_line" | grep -q 'version="'; then
      version=$(printf '%s' "$model_line" | sed -n 's/.*version="\([0-9a-f]\{12\}\).*/\1/p')
      ok "workers report model_info version=${version}"
    else
      fail 'workers do not export model_info; the model version is unobservable'
    fi
  fi
fi

# --- fraud scorer -----------------------------------------------------------

heading 'Fraud scorer'

fraud_allocs=$(nomad_api /v1/job/fraud-consumer/allocations 2>/dev/null || printf '[]')
fraud_running=$(printf '%s' "$fraud_allocs" | jq -r '[.[] | select(.ClientStatus=="running")] | length' 2>/dev/null || printf '0')

if [ "${fraud_running:-0}" -eq 0 ]; then
  note 'fraud-consumer is not deployed; run `make build && make deploy`'
else
  ok "fraud-consumer: ${fraud_running} allocation(s) running"

  fraud_misplaced=$(printf '%s' "$fraud_allocs" | jq -r --argjson nodes "$nodes_json" \
    '[.[] | select(.ClientStatus=="running") | .NodeName] as $names
     | [$nodes[] | select(.NodeClass=="data") | .Name] as $data
     | [$names[] | select(. as $n | $data | index($n))] | length' 2>/dev/null || printf '0')
  if [ "${fraud_misplaced:-0}" -eq 0 ]; then
    ok 'fraud-consumer allocations are on compute nodes only'
  else
    fail "${fraud_misplaced} fraud-consumer allocation(s) landed on the data node"
  fi

  if curl -fsS -m 5 "${TRAEFIK_API}/api/http/routers" 2>/dev/null \
       | jq -e '.[] | select(.name | startswith("fraud@"))' >/dev/null 2>&1; then
    ok 'fraud route discovered by Traefik from service tags'
  else
    fail 'no fraud route in Traefik; the service tags are not being discovered'
  fi

  code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:8080/fraud/readyz 2>/dev/null || printf '000')
  if [ "$code" = "200" ]; then
    ok 'fraud-consumer /readyz answers 200 through Traefik'
  else
    fail "fraud-consumer /readyz through Traefik returned ${code}"
  fi

  metrics=$(curl -fsS -m 5 http://127.0.0.1:8080/fraud/metrics 2>/dev/null || printf '')
  if printf '%s' "$metrics" | grep -q 'fraud_consumer_lag_entries'; then
    ok 'fraud_consumer_lag_entries is exported'
  else
    fail 'fraud_consumer_lag_entries is missing from /metrics'
  fi
  if printf '%s' "$metrics" | grep -q 'model_info'; then
    version=$(printf '%s' "$metrics" | sed -n 's/.*model_info{[^}]*version="\([0-9a-f]\{12\}\).*/\1/p' | head -n 1)
    ok "fraud-consumer reports model_info version=${version:-present}"
  else
    fail 'fraud-consumer does not export model_info'
  fi

  producer_ok=$(nomad_api /v1/job/fraud-producer 2>/dev/null | jq -r '.ParameterizedJob != null' 2>/dev/null || printf 'false')
  if [ "$producer_ok" = "true" ]; then
    ok 'fraud-producer is registered as a parameterized batch job'
  else
    fail 'fraud-producer is not registered; `make replay` cannot dispatch'
  fi
fi

# --- observability ----------------------------------------------------------
#
# The silent-success failure mode: Prometheus starts, the health check
# passes, and it scrapes nothing useful. These assertions are what would
# have caught a wrong Nomad SD filter or a Traefik tag that v3 ignored.

heading 'Observability'

PROM_URL="http://127.0.0.1:8080/prometheus"
GRAF_URL="http://127.0.0.1:8080/grafana"

if [ -n "$overview" ]; then
  if curl -fsS -m 5 "${TRAEFIK_API}/api/http/routers" 2>/dev/null \
       | jq -e '.[] | select(.name | startswith("prometheus@"))' >/dev/null 2>&1; then
    ok 'prometheus route discovered by Traefik from service tags'
  else
    fail 'no prometheus route in Traefik; the service tags are not being discovered'
  fi
  if curl -fsS -m 5 "${TRAEFIK_API}/api/http/routers" 2>/dev/null \
       | jq -e '.[] | select(.name | startswith("grafana@"))' >/dev/null 2>&1; then
    ok 'grafana route discovered by Traefik from service tags'
  else
    fail 'no grafana route in Traefik; the service tags are not being discovered'
  fi
fi

targets=$(curl -fsS -m 10 "${PROM_URL}/api/v1/targets" 2>/dev/null || printf '')
if [ -z "$targets" ]; then
  fail "Prometheus API is not reachable at ${PROM_URL}/api/v1/targets"
else
  down=$(printf '%s' "$targets" | jq -r '[.data.activeTargets[] | select(.health != "up")] | length' 2>/dev/null || printf '1')
  up=$(printf '%s' "$targets" | jq -r '[.data.activeTargets[] | select(.health == "up")] | length' 2>/dev/null || printf '0')
  jobs=$(printf '%s' "$targets" | jq -r '[.data.activeTargets[].labels.job] | unique | sort | join(",")' 2>/dev/null || printf '')
  info "  scrape targets up=${up} down=${down} jobs=${jobs}"

  if [ "${down:-1}" -ne 0 ]; then
    fail "${down} Prometheus target(s) are not up"
  else
    ok "all ${up} Prometheus target(s) are up"
  fi

  # App jobs are optional here: `make deploy` without a built image
  # skips them on purpose. Traefik and Prometheus must still appear,
  # or Nomad SD is doing nothing.
  want_jobs="traefik prometheus"
  if [ "${api_running:-0}" -gt 0 ]; then
    want_jobs="${want_jobs} batch-api batch-worker"
  fi
  if [ "${fraud_running:-0}" -gt 0 ]; then
    want_jobs="${want_jobs} fraud-consumer"
  fi

  for want in $want_jobs; do
    if printf '%s' "$jobs" | grep -Eq "(^|,)${want}(,|$)"; then
      ok "Prometheus discovered ${want}"
    else
      fail "Prometheus has no ${want} target; Nomad SD is not picking up the metrics tag"
    fi
  done
fi

if [ "${fraud_running:-0}" -gt 0 ]; then
  lag=$(curl -fsS -m 10 -G "${PROM_URL}/api/v1/query" \
    --data-urlencode 'query=fraud_consumer_lag_entries' 2>/dev/null || printf '')
  if printf '%s' "$lag" | jq -e '.status == "success" and (.data.result | length) > 0' >/dev/null 2>&1; then
    lag_val=$(printf '%s' "$lag" | jq -r '.data.result[0].value[1]' 2>/dev/null || printf '?')
    ok "fraud_consumer_lag_entries is queryable (${lag_val})"
  else
    fail 'PromQL fraud_consumer_lag_entries returned no result'
  fi
fi

thru=$(curl -fsS -m 10 -G "${PROM_URL}/api/v1/query" \
  --data-urlencode 'query=rate(batch_rows_scored_total[1m])' 2>/dev/null || printf '')
if printf '%s' "$thru" | jq -e '.status == "success"' >/dev/null 2>&1; then
  ok 'PromQL rate(batch_rows_scored_total[1m]) is queryable'
else
  fail 'PromQL rate(batch_rows_scored_total[1m]) failed'
fi

graf_health=$(curl -fsS -m 10 "${GRAF_URL}/api/health" 2>/dev/null || printf '')
if printf '%s' "$graf_health" | grep -q '"database"[[:space:]]*:[[:space:]]*"ok"'; then
  ok 'Grafana /api/health reports database=ok through Traefik'
else
  fail "Grafana /api/health through Traefik did not report database=ok (${graf_health:-unreachable})"
fi

dash=$(curl -fsS -m 10 "${GRAF_URL}/api/dashboards/uid/platform" 2>/dev/null || printf '')
if printf '%s' "$dash" | jq -e '.dashboard.uid == "platform"' >/dev/null 2>&1; then
  ok 'Grafana has provisioned the platform dashboard'
else
  fail 'Grafana dashboard uid=platform is not provisioned'
fi

# --- result -----------------------------------------------------------------

heading 'Result'
if [ "$failures" -ne 0 ]; then
  err "platform-status: ${failures} problem(s) found"
  exit 1
fi

ok 'data layer is deployed, pinned to the data node, migrated and answering'
