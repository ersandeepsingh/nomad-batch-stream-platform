#!/usr/bin/env bash
set -Eeuo pipefail

# Loads held-out fraud labels into the ground_truth table.
#
# The producer strips is_fraud from every emitted event, so the only way to
# compare predictions after a replay is to load the labels separately. This
# script is that path. Nothing on the serving path reads this table.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

REPLAY_SRC="${REPO_ROOT}/data/card_replay.csv"
TRUTH_SRC="${REPO_ROOT}/data/card_ground_truth.csv"
STAGED="${REPO_ROOT}/.tmp/ground_truth.csv"
GUEST_FILE="/tmp/ground_truth.csv"

require_limactl
instance_exists || die 'cluster does not exist. Run: make up'
[ "$(instance_status)" = "Running" ] || die 'cluster is not running. Run: make up'

mkdir -p "${REPO_ROOT}/.tmp"

extract_labels() {
  local src="$1"
  awk -F, 'BEGIN{OFS=","}
    NR==1 {
      for (i=1;i<=NF;i++) { if ($i=="trans_num") tn=i; if ($i=="is_fraud") fr=i }
      if (!tn || !fr) { print "ERROR: file is missing trans_num or is_fraud" > "/dev/stderr"; exit 1 }
      print "trans_num,is_fraud"
      next
    }
    { print $tn, $fr }
  ' "$src"
}

if [ -f "$TRUTH_SRC" ]; then
  info "using ${TRUTH_SRC}"
  extract_labels "$TRUTH_SRC" > "$STAGED"
elif [ -f "$REPLAY_SRC" ]; then
  info "deriving labels from ${REPLAY_SRC}"
  extract_labels "$REPLAY_SRC" > "$STAGED"
else
  die 'no label source found. Run `make data` (and `make train` for the compact file).'
fi

rows=$(( $(wc -l < "$STAGED" | tr -d ' ') - 1 ))
info "  ${rows} labels to load"

heading 'Loading ground_truth'

limactl copy "$STAGED" "${LIMA_INSTANCE}:${GUEST_FILE}"

# COPY FROM a file so the load, the merge and the count share one session.
# COPY FROM STDIN would consume the rest of the script and skip the INSERT.
in_guest bash -c '
  set -euo pipefail
  export NOMAD_ADDR=http://127.0.0.1:4646
  pw=$(nomad var get -item=postgres_password nomad/jobs)
  container=$(sudo docker ps --filter "name=postgres" --format "{{.Names}}" | head -n1)
  [ -n "$container" ] || { echo "postgres container not running" >&2; exit 1; }
  sudo docker cp '"$GUEST_FILE"' "$container:/tmp/ground_truth.csv"
  sudo docker exec "$container" env PGPASSWORD="$pw" psql -h 127.0.0.1 -p 5432 -U platform -d platform \
    -v ON_ERROR_STOP=1 \
    -c "CREATE TEMP TABLE gt_stage (trans_num text PRIMARY KEY, is_fraud boolean);
        COPY gt_stage (trans_num, is_fraud) FROM '"'"'/tmp/ground_truth.csv'"'"' WITH (FORMAT csv, HEADER true);
        INSERT INTO ground_truth (trans_num, is_fraud) SELECT trans_num, is_fraud FROM gt_stage ON CONFLICT (trans_num) DO NOTHING;
        SELECT count(*) FROM ground_truth;"
'

ok "ground_truth loaded (${rows} source rows; existing keys left in place)"
