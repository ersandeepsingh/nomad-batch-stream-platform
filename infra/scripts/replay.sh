#!/usr/bin/env bash
set -Eeuo pipefail

# Dispatch a fraud-producer replay and wait for it to finish.
#
#   make replay
#   make replay ARGS="rate=100x limit=50000"
#   make replay ARGS="rate=max limit=50000 reset=1"
#
# `reset=1` empties the stream and the processed/alert tables so the run is a
# clean demonstration rather than an append. ground_truth is never touched.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

RATE="max"
LIMIT="50000"
RESET="0"

for arg in "$@"; do
  case "$arg" in
    rate=*)   RATE="${arg#rate=}" ;;
    limit=*)  LIMIT="${arg#limit=}" ;;
    reset=*)  RESET="${arg#reset=}" ;;
    *) die "unknown argument ${arg} (want rate=… limit=… reset=1)" ;;
  esac
done

require_limactl
instance_exists || die 'cluster does not exist. Run: make up'
[ "$(instance_status)" = "Running" ] || die 'cluster is not running. Run: make up'

nomad_api /v1/job/fraud-producer >/dev/null 2>&1 || \
  die 'fraud-producer is not registered. Run: make build && make deploy'

# --- helpers ---------------------------------------------------------------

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

# --- optional reset --------------------------------------------------------

if [ "$RESET" = "1" ]; then
  heading 'Resetting stream and processed tables'
  # Trim, do not DEL. Deleting the key also deletes the consumer group, and
  # the already-running consumers would then sit in a NOGROUP loop until
  # restarted. XTRIM keeps the group; they just see an empty backlog.
  redis_cmd XTRIM transactions MAXLEN 0 >/dev/null || true
  pg_query 'TRUNCATE fraud_alerts, processed_transactions;' >/dev/null
  ok 'stream and processed tables emptied; ground_truth left intact'
fi

# --- dispatch --------------------------------------------------------------

heading "Dispatching fraud-producer (rate=${RATE} limit=${LIMIT})"

dispatch_out=$(in_guest bash -c "
  export NOMAD_ADDR=http://127.0.0.1:4646
  nomad job dispatch -detach -meta rate='${RATE}' -meta limit='${LIMIT}' fraud-producer
")
info "$dispatch_out"

dispatched=$(printf '%s' "$dispatch_out" | awk -F= '/Dispatched Job ID/{gsub(/[ \t]/,"",$2); print $2}')
if [ -z "$dispatched" ]; then
  die 'could not parse dispatched job id from nomad output'
fi
ok "dispatched job: ${dispatched}"

# --- wait ------------------------------------------------------------------

heading 'Waiting for replay to finish'
deadline=$(( $(date +%s) + 600 ))
while :; do
  status=$(nomad_api "/v1/job/${dispatched}" 2>/dev/null | jq -r '.Status // "unknown"' 2>/dev/null || printf 'unknown')
  case "$status" in
    dead)
      alloc_status=$(nomad_api "/v1/job/${dispatched}/allocations" 2>/dev/null \
        | jq -r 'sort_by(.CreateTime) | last | .ClientStatus // "unknown"' 2>/dev/null || printf 'unknown')
      if [ "$alloc_status" != "complete" ]; then
        err "producer ended as ${alloc_status}"
        in_guest bash -c "
          export NOMAD_ADDR=http://127.0.0.1:4646
          alloc=\$(curl -fsS \"\$NOMAD_ADDR/v1/job/${dispatched}/allocations\" | jq -r 'sort_by(.CreateTime) | last | .ID')
          [ -n \"\$alloc\" ] && nomad alloc logs \"\$alloc\" 2>/dev/null | tail -40
        " >&2 || true
        exit 1
      fi
      ok 'producer completed'
      break
      ;;
    running|pending)
      xlen=$(redis_cmd XLEN transactions 2>/dev/null | tr -d '[:space:]' || printf '?')
      processed=$(pg_query 'SELECT count(*) FROM processed_transactions;' 2>/dev/null || printf '?')
      info "  status=${status}  stream=${xlen}  processed=${processed}"
      ;;
    *)
      info "  status=${status}"
      ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    die "producer did not finish within 600s (last status: ${status})"
  fi
  sleep 3
done

# Give the consumer a moment to drain whatever the producer just wrote.
sleep 2
drain_deadline=$(( $(date +%s) + 120 ))
while :; do
  lag=$(redis_cmd XINFO GROUPS transactions 2>/dev/null | awk '/lag/{print $2; exit}' || printf '')
  pending=$(redis_cmd XPENDING transactions fraud-scorers 2>/dev/null | awk 'NR==1{print $1}' || printf '')
  # XINFO GROUPS output is a flat list; lag may be empty if the group is gone.
  processed=$(pg_query 'SELECT count(*) FROM processed_transactions;')
  xlen=$(redis_cmd XLEN transactions | tr -d '[:space:]')
  info "  draining: stream=${xlen} processed=${processed} pending=${pending:-?} lag=${lag:-?}"
  if [ -n "$LIMIT" ] && [ "$LIMIT" != "0" ] && [ "${processed:-0}" -ge "${LIMIT}" ] 2>/dev/null; then
    break
  fi
  if [ -n "$xlen" ] && [ "$xlen" != "?" ] && [ "${processed:-0}" -ge "$xlen" ] 2>/dev/null; then
    break
  fi
  if [ "$(date +%s)" -ge "$drain_deadline" ]; then
    warn 'consumer did not fully drain within 120s; reporting current counts'
    break
  fi
  sleep 2
done

# --- evidence --------------------------------------------------------------

heading 'Delivery invariant (ADR-007)'
processed=$(pg_query 'SELECT count(*) FROM processed_transactions;')
distinct=$(pg_query 'SELECT count(DISTINCT trans_num) FROM processed_transactions;')
alerts=$(pg_query 'SELECT count(*) FROM fraud_alerts;')

printf '  processed: %s\n' "$processed"
printf '  distinct:  %s\n' "$distinct"
printf '  alerts:    %s\n' "$alerts"

if [ "$processed" != "$distinct" ]; then
  die "dedup invariant violated: count(*)=${processed} count(distinct)=${distinct}"
fi
ok "count(*) = count(DISTINCT trans_num) = ${processed}"

heading 'Stream payload sample (must not contain is_fraud)'
sample_file="${REPO_ROOT}/.tmp/stream-sample.txt"
mkdir -p "${REPO_ROOT}/.tmp"
redis_cmd XRANGE transactions - + COUNT 1 > "$sample_file" || true
if grep -qi is_fraud "$sample_file"; then
  die 'a stream entry contains is_fraud; the producer leaked the label'
fi
ok 'sampled entry has no is_fraud field'
head -c 400 "$sample_file"
printf '\n'

heading 'Ground-truth comparison'
truth=$(pg_query 'SELECT count(*) FROM ground_truth;')
if [ "${truth:-0}" -eq 0 ]; then
  note 'ground_truth is empty; run `make load-labels` for the after-the-fact join'
else
  comparison=$(in_guest bash -c '
    set -euo pipefail
    export NOMAD_ADDR=http://127.0.0.1:4646
    pw=$(nomad var get -item=postgres_password nomad/jobs)
    sudo docker exec "$(sudo docker ps --filter "name=postgres" --format "{{.Names}}" | head -n1)" \
      env PGPASSWORD="$pw" psql -tAq -h 127.0.0.1 -p 5432 -U platform -d platform \
      -c "SELECT
            count(*) FILTER (WHERE p.is_flagged AND g.is_fraud)     AS tp,
            count(*) FILTER (WHERE p.is_flagged AND NOT g.is_fraud) AS fp,
            count(*) FILTER (WHERE NOT p.is_flagged AND g.is_fraud) AS fn,
            count(*) FILTER (WHERE p.is_flagged)                    AS flagged
          FROM processed_transactions p
          JOIN ground_truth g USING (trans_num);"
  ')
  info "  tp/fp/fn/flagged: ${comparison}"
  ok "joined ${processed} predictions against ground_truth (${truth} labels loaded)"
fi

heading 'Producer logs (last lines)'
in_guest bash -c "
  export NOMAD_ADDR=http://127.0.0.1:4646
  alloc=\$(curl -fsS \"\$NOMAD_ADDR/v1/job/${dispatched}/allocations\" | jq -r 'sort_by(.CreateTime) | last | .ID')
  [ -n \"\$alloc\" ] && nomad alloc logs \"\$alloc\" 2>/dev/null | tail -8
" || true

ok "replay finished: ${processed} distinct transactions, ${alerts} alerts"
