#!/usr/bin/env bash
set -Eeuo pipefail

# The five scenes in DEMO.md, as assertions. A scene that "looks right" but
# fails an invariant exits non-zero. This is the walkthrough, not a slideshow.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

BATCH_URL="http://127.0.0.1:8080/batch"
FRAUD_URL="http://127.0.0.1:8080/fraud"
PROM_URL="http://127.0.0.1:8080/prometheus"
NDJSON="${REPO_ROOT}/data/agnews_train.ndjson"
EXPECTED_ROWS=120000
LAG_LIMIT=20000
ROLLOUT_LIMIT=30000
SCORE_BODY='{"trans_num":"0b242abb623afc578575680df30655b9","unix_time":1325376018,"cc_num":"2703186189652095","amt":4.97,"category":"misc_net","merchant":"fraud_Rippin, Kub and Mann","city_pop":3495,"lat":36.0788,"long":-81.1781,"merch_lat":36.011293,"merch_long":-82.048315}'

require_limactl
command -v jq >/dev/null 2>&1 || die 'jq is required on the host. Run `make doctor`.'
command -v curl >/dev/null 2>&1 || die 'curl is required on the host. Run `make doctor`.'

instance_exists || die 'cluster does not exist. Run: make up'
[ "$(instance_status)" = "Running" ] || die 'cluster is not running. Run: make up'

failures=0
fail() {
  err "$*"
  failures=$((failures + 1))
}

pg_query() {
  local sql="$1"
  in_guest bash -c '
    set -euo pipefail
    export NOMAD_ADDR=http://127.0.0.1:4646
    pw=$(nomad var get -item=postgres_password nomad/jobs)
    sudo docker exec "$(sudo docker ps --filter "name=postgres" --format "{{.Names}}" | head -n1)" \
      env PGPASSWORD="$pw" psql -tAq -h 127.0.0.1 -p 5432 -U platform -d platform \
      -c "'"$sql"'"
  ' | tr -d '[:space:]'
}

redis_cmd() {
  in_guest bash -c '
    sudo docker exec "$(sudo docker ps --filter "name=redis" --format "{{.Names}}" | head -n1)" \
      redis-cli '"$*"'
  '
}

running_allocs() {
  local job="$1"
  nomad_api "/v1/job/${job}/allocations" 2>/dev/null \
    | jq -r '[.[] | select(.ClientStatus=="running")] | length' 2>/dev/null || printf '0'
}

wait_alloc_count() {
  local job="$1"
  local want="$2"
  local timeout="${3:-90}"
  local deadline count
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    count=$(running_allocs "$job")
    info "  ${job} running=${count} (want ${want})"
    if [ "${count:-0}" -eq "$want" ]; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      return 1
    fi
    sleep 3
  done
}

scale_job() {
  local job="$1"
  local count="$2"
  in_guest bash -c "
    export NOMAD_ADDR=http://127.0.0.1:4646
    nomad job scale -detach '${job}' '${count}'
  " >/dev/null
}

# Set by dispatch_producer. Not printed: callers that captured stdout
# once treated the Nomad banner as the job id and then polled nothing.
DISPATCHED_JOB=""

dispatch_producer() {
  local rate="$1"
  local limit="$2"
  local out
  out=$(in_guest bash -c "
    export NOMAD_ADDR=http://127.0.0.1:4646
    nomad job dispatch -detach -meta rate='${rate}' -meta limit='${limit}' fraud-producer
  ")
  info "$out"
  DISPATCHED_JOB=$(printf '%s' "$out" | awk -F= '/Dispatched Job ID/{gsub(/[ \t]/,"",$2); print $2}')
  [ -n "$DISPATCHED_JOB" ] || die 'could not parse dispatched job id'
  ok "dispatched job: ${DISPATCHED_JOB}"
}

job_api() {
  # Dispatched ids are parent/dispatch-…; the slash has to be encoded or
  # the API treats it as an extra path segment and returns nothing.
  local id="$1"
  local rest="$2"
  local encoded
  encoded=$(printf '%s' "$id" | sed 's|/|%2F|g')
  nomad_api "/v1/job/${encoded}${rest}"
}

wait_producer() {
  local dispatched="$1"
  local deadline status alloc_status
  deadline=$(( $(date +%s) + 600 ))
  while :; do
    status=$(job_api "$dispatched" '' 2>/dev/null | jq -r '.Status // "unknown"' 2>/dev/null || printf 'unknown')
    case "$status" in
      dead)
        alloc_status=$(job_api "$dispatched" '/allocations' 2>/dev/null \
          | jq -r 'sort_by(.CreateTime) | last | .ClientStatus // "unknown"' 2>/dev/null || printf 'unknown')
        [ "$alloc_status" = "complete" ] || die "producer ended as ${alloc_status}"
        ok "producer ${dispatched} completed"
        return 0
        ;;
      running|pending)
        info "  producer status=${status} stream=$(redis_cmd XLEN transactions 2>/dev/null | tr -d '[:space:]')"
        ;;
      *)
        info "  producer status=${status}"
        ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      die "producer did not finish within 600s (last status: ${status})"
    fi
    sleep 2
  done
}

wait_processed() {
  local want="$1"
  local timeout="${2:-180}"
  local deadline processed lag
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    processed=$(pg_query 'SELECT count(*) FROM processed_transactions;' 2>/dev/null || printf '0')
    lag=$(redis_cmd XINFO GROUPS transactions 2>/dev/null | awk '/lag/{print $2; exit}' || printf '?')
    info "  processed=${processed} lag=${lag:-?}"
    if [ "${processed:-0}" -ge "$want" ] 2>/dev/null; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

reset_stream() {
  redis_cmd XTRIM transactions MAXLEN 0 >/dev/null || true
  pg_query 'TRUNCATE fraud_alerts, processed_transactions;' >/dev/null
}

assert_distinct() {
  local processed distinct
  processed=$(pg_query 'SELECT count(*) FROM processed_transactions;')
  distinct=$(pg_query 'SELECT count(DISTINCT trans_num) FROM processed_transactions;')
  printf '  processed=%s distinct=%s\n' "$processed" "$distinct"
  if [ "$processed" != "$distinct" ]; then
    die "dedup invariant violated: count(*)=${processed} count(DISTINCT)=${distinct}"
  fi
  ok "count(*) = count(DISTINCT trans_num) = ${processed}"
}

ensure_ndjson() {
  local lines
  if [ -f "$NDJSON" ]; then
    lines=$(wc -l < "$NDJSON" | tr -d ' ')
    if [ "${lines:-0}" -ge "$EXPECTED_ROWS" ]; then
      ok "NDJSON ready (${lines} lines)"
      return 0
    fi
  fi
  [ -f "${REPO_ROOT}/data/agnews_train.parquet" ] || \
    die 'data/agnews_train.parquet is missing. Run: make data'

  heading 'Writing data/agnews_train.ndjson from the parquet'
  # shellcheck source=scripts/python-env.sh
  . "${REPO_ROOT}/scripts/python-env.sh"
  ensure_python_env
  "$VENV_PYTHON" -c "
import pandas as pd, json
from pathlib import Path
src = Path(r'${REPO_ROOT}/data/agnews_train.parquet')
dst = Path(r'${NDJSON}')
with dst.open('w') as out:
    for t in pd.read_parquet(src)['text']:
        out.write(json.dumps(str(t)))
        out.write('\n')
print(f'wrote {dst} rows={sum(1 for _ in dst.open())}')
"
  lines=$(wc -l < "$NDJSON" | tr -d ' ')
  [ "${lines:-0}" -ge "$EXPECTED_ROWS" ] || die "NDJSON has ${lines} lines; expected ${EXPECTED_ROWS}"
}

image_tag() {
  [ -f "${REPO_ROOT}/.tmp-image-tag" ] || die 'no image tag. Run: make build'
  tr -d '[:space:]' < "${REPO_ROOT}/.tmp-image-tag"
}

wait_ingress() {
  local deadline code
  deadline=$(( $(date +%s) + 90 ))
  while :; do
    code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "${BATCH_URL}/readyz" 2>/dev/null || printf '000')
    if [ "$code" = "200" ]; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      die "batch-api /readyz is ${code}. Run: make deploy"
    fi
    sleep 3
  done
}

# --- 1. cluster up ----------------------------------------------------------

scene_cluster() {
  heading '1. Cluster up'
  "${script_dir}/cluster-status.sh"
  wait_ingress
  "${script_dir}/platform-status.sh"
}

# --- 2–3. 120k batch + worker kill ------------------------------------------

scene_batch_kill() {
  heading '2–3. 120k batch submitted; worker killed mid-job'
  ensure_ndjson

  local key job http body scored claimed status deadline alloc
  key="demo-120k-$(date +%s)"

  info "POST /batch/jobs (${EXPECTED_ROWS} rows, Idempotency-Key=${key})"
  body=$(mktemp)
  http=$(curl -sS -o "$body" -w '%{http_code}' -m 60 \
    -X POST "${BATCH_URL}/jobs" \
    -H 'Content-Type: application/x-ndjson' \
    -H "Idempotency-Key: ${key}" \
    --data-binary "@${NDJSON}" || printf '000')
  cat "$body"
  printf '\n'
  if [ "$http" != "202" ]; then
    rm -f "$body"
    die "POST /batch/jobs returned ${http}; want 202"
  fi
  job=$(jq -r '.job_id' "$body")
  rm -f "$body"
  [ -n "$job" ] && [ "$job" != "null" ] || die 'POST /batch/jobs returned no job_id'
  ok "accepted job ${job}"

  info 'waiting for the first chunks to be claimed'
  deadline=$(( $(date +%s) + 40 ))
  while :; do
    body=$(curl -fsS -m 5 "${BATCH_URL}/jobs/${job}" 2>/dev/null || printf '{}')
    scored=$(printf '%s' "$body" | jq -r '.scored_rows // 0')
    claimed=$(printf '%s' "$body" | jq -r '.chunks.claimed // 0')
    status=$(printf '%s' "$body" | jq -r '.status // "unknown"')
    info "  status=${status} scored=${scored} claimed=${claimed}"
    if [ "${scored:-0}" -ge 2000 ] 2>/dev/null || [ "${claimed:-0}" -ge 1 ] 2>/dev/null; then
      break
    fi
    if [ "$status" = "done" ]; then
      fail 'job finished before a worker could be killed; workers are faster than the poll'
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      die 'workers never claimed a chunk; nothing to kill mid-job'
    fi
    sleep 0.3
  done

  alloc=$(nomad_api /v1/job/batch-worker/allocations \
    | jq -r '[.[] | select(.ClientStatus=="running")][0].ID // empty')
  [ -n "$alloc" ] || die 'no running batch-worker allocation to kill'
  info "SIGKILL ${alloc}"
  in_guest bash -c "
    export NOMAD_ADDR=http://127.0.0.1:4646
    nomad alloc signal -s SIGKILL '${alloc}'
  "
  ok "killed worker ${alloc}"

  info 'waiting for the job to finish (lease reclaim is 60s if a chunk was held)'
  deadline=$(( $(date +%s) + 180 ))
  while :; do
    body=$(curl -fsS -m 5 "${BATCH_URL}/jobs/${job}" 2>/dev/null || printf '{}')
    status=$(printf '%s' "$body" | jq -r '.status // "unknown"')
    scored=$(printf '%s' "$body" | jq -r '.scored_rows // 0')
    claimed=$(printf '%s' "$body" | jq -r '.chunks.claimed // 0')
    info "  status=${status} scored=${scored} claimed=${claimed}"
    if [ "$status" = "done" ]; then
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      die "batch job did not finish within 180s (status=${status} scored=${scored})"
    fi
    sleep 3
  done

  local rows distinct unscored
  rows=$(pg_query "SELECT count(*) FROM batch_items WHERE job_id='${job}';")
  distinct=$(pg_query "SELECT count(DISTINCT row_id) FROM batch_items WHERE job_id='${job}';")
  unscored=$(pg_query "SELECT count(*) FROM batch_items WHERE job_id='${job}' AND predicted_label IS NULL;")
  printf '  rows=%s distinct=%s unscored=%s\n' "$rows" "$distinct" "$unscored"
  if [ "$rows" = "$EXPECTED_ROWS" ] && [ "$distinct" = "$EXPECTED_ROWS" ] && [ "$unscored" = "0" ]; then
    ok "120,000 rows scored exactly once after the worker death"
  else
    die "batch invariant failed: rows=${rows} distinct=${distinct} unscored=${unscored}"
  fi
}

# --- 4. replay with lag visible ---------------------------------------------

scene_lag() {
  heading '4. Stream replaying with lag visible'

  "${script_dir}/stage-replay-data.sh"

  local truth
  truth=$(pg_query 'SELECT count(*) FROM ground_truth;' 2>/dev/null || printf '0')
  if [ "${truth:-0}" -eq 0 ]; then
    "${script_dir}/load-ground-truth.sh"
  else
    ok "ground_truth already loaded (${truth} rows)"
  fi

  # Scaling to 0 leaves no running container. If the local image has
  # been evicted, scale-up then tries a registry pull and fails. Check
  # first so that failure is loud and named.
  tag=$(image_tag)
  if ! in_guest sudo docker image inspect "fraud-scorer:${tag}" >/dev/null 2>&1; then
    die "image fraud-scorer:${tag} is not in the guest. Run: make build"
  fi

  info 'scaling fraud-consumer to 0 so the backlog cannot hide'
  scale_job fraud-consumer 0
  wait_alloc_count fraud-consumer 0 90 || die 'fraud-consumer did not scale to 0'

  reset_stream
  ok 'stream and processed tables emptied'

  local xlen processed
  dispatch_producer max "$LAG_LIMIT"
  wait_producer "$DISPATCHED_JOB"

  xlen=$(redis_cmd XLEN transactions | tr -d '[:space:]')
  processed=$(pg_query 'SELECT count(*) FROM processed_transactions;')
  printf '  XLEN=%s processed=%s\n' "$xlen" "$processed"
  if [ "${xlen:-0}" -lt "$LAG_LIMIT" ]; then
    die "stream length ${xlen} is below ${LAG_LIMIT}"
  fi
  if [ "${processed:-0}" -ge "$xlen" ]; then
    die 'processed caught the stream with no consumers; lag was never visible'
  fi
  ok "lag visible: ${xlen} unread, ${processed} processed"

  info 'scaling fraud-consumer back to 2'
  scale_job fraud-consumer 2
  wait_alloc_count fraud-consumer 2 120 || die 'fraud-consumer did not return to 2'

  wait_processed "$LAG_LIMIT" 180 || die "consumer did not drain ${LAG_LIMIT} entries"
  assert_distinct

  local sample
  sample=$(redis_cmd XRANGE transactions - + COUNT 1 || true)
  if printf '%s' "$sample" | grep -qi is_fraud; then
    die 'a stream entry contains is_fraud; the producer leaked the label'
  fi
  ok 'sampled stream entry has no is_fraud field'

  local prom
  prom=$(curl -fsS -m 10 -G "${PROM_URL}/api/v1/query" \
    --data-urlencode 'query=fraud_consumer_lag_entries' 2>/dev/null || printf '')
  if printf '%s' "$prom" | jq -e '.status == "success" and (.data.result | length) > 0' >/dev/null 2>&1; then
    ok "Prometheus fraud_consumer_lag_entries=$(printf '%s' "$prom" | jq -r '[.data.result[].value[1]] | max')"
  else
    fail 'Prometheus did not return fraud_consumer_lag_entries after the drain'
  fi
}

# --- 5. rolling deploy ------------------------------------------------------

scene_rollout() {
  heading '5. Rolling deploy of the stateful consumer'

  local tag version dep_id dep_status deadline
  tag=$(image_tag)
  version="demo-$(date +%s)"

  reset_stream
  dispatch_producer max "$ROLLOUT_LIMIT"
  info "replay ${DISPATCHED_JOB} in flight; submitting service_version=${version}"

  in_guest mkdir -p /tmp/nomad-deploy/infra/jobs
  limactl copy "${REPO_ROOT}/infra/jobs/fraud-consumer.nomad.hcl" \
    "${LIMA_INSTANCE}:/tmp/nomad-deploy/infra/jobs/fraud-consumer.nomad.hcl"
  in_guest bash -c "
    set -euo pipefail
    export NOMAD_ADDR=http://127.0.0.1:4646
    cd /tmp/nomad-deploy/infra/jobs
    nomad job run -detach -var=image_tag='${tag}' -var=service_version='${version}' fraud-consumer.nomad.hcl
  "

  wait_producer "$DISPATCHED_JOB"

  deadline=$(( $(date +%s) + 180 ))
  while :; do
    dep_status=$(nomad_api /v1/job/fraud-consumer/deployment 2>/dev/null \
      | jq -r '.Status // "unknown"' 2>/dev/null || printf 'unknown')
    dep_id=$(nomad_api /v1/job/fraud-consumer/deployment 2>/dev/null \
      | jq -r '.ID // empty' 2>/dev/null || printf '')
    info "  deployment ${dep_id:-?} status=${dep_status}"
    case "$dep_status" in
      successful)
        ok "deployment ${dep_id} successful (service_version=${version})"
        break
        ;;
      failed|cancelled)
        die "deployment ${dep_id} ${dep_status}"
        ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      die "deployment did not succeed within 180s (last status: ${dep_status})"
    fi
    sleep 4
  done

  wait_processed "$ROLLOUT_LIMIT" 180 || die "consumer did not drain ${ROLLOUT_LIMIT} entries after the rollout"
  assert_distinct

  local code score
  score=$(mktemp)
  code=$(curl -sS -o "$score" -w '%{http_code}' -m 10 \
    -X POST "${FRAUD_URL}/score" \
    -H 'Content-Type: application/json' \
    -d "$SCORE_BODY" || printf '000')
  cat "$score"
  printf '\n'
  if [ "$code" != "200" ]; then
    rm -f "$score"
    die "POST /fraud/score returned ${code} after the rollout"
  fi
  ok "POST /fraud/score returned 200 after the rollout"
  rm -f "$score"
}

# --- main -------------------------------------------------------------------

main() {
  scene_cluster
  scene_batch_kill
  scene_lag
  scene_rollout

  heading 'Result'
  if [ "$failures" -ne 0 ]; then
    err "demo: ${failures} problem(s) found"
    exit 1
  fi
  ok 'all five scenes held: cluster, 120k batch, worker kill, lag, rolling deploy'
  info 'Grafana:    http://127.0.0.1:8080/grafana'
  info 'Prometheus: http://127.0.0.1:8080/prometheus'
}

main "$@"
