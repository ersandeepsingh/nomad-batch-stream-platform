#!/usr/bin/env bash
set -Eeuo pipefail

# Reports the cluster's actual shape and asserts it matches what the
# configuration claims.
#
# This is the verification command behind acceptance rows S1, S8 and P1.1. It
# exits non-zero when the cluster is not the expected shape, so it can stand as
# an assertion in a demo transcript rather than something a human eyeballs.
#
# The Nomad API is queried once, inside the guest, and the JSON is processed
# here. Querying per-field over `limactl shell` would be one SSH round trip per
# question and slow enough to be annoying.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

failures=0

fail() {
  err "$*"
  failures=$((failures + 1))
}

require_limactl

command -v jq >/dev/null 2>&1 || die 'jq is required on the host for this command. Run `make doctor`.'

instance_exists || die "Lima instance '${LIMA_INSTANCE}' does not exist. Run: make up"

current_status=$(instance_status)
if [ "$current_status" != "Running" ]; then
  die "Lima instance '${LIMA_INSTANCE}' is '${current_status:-unknown}', not Running. Run: make up"
fi

load_versions

# --- collect ---------------------------------------------------------------

guest_version=$(in_guest /usr/local/bin/nomad version 2>/dev/null | head -n 1 || true)
leader=$(nomad_api /v1/status/leader 2>/dev/null | tr -d '"' || true)
nodes_json=$(nomad_api /v1/nodes 2>/dev/null || printf '[]')

# --- version ---------------------------------------------------------------

heading 'Nomad version'
info "  running: ${guest_version:-unavailable}"
info "  pinned:  ${NOMAD_VERSION} (versions.env)"

if [ -z "$guest_version" ]; then
  fail 'could not read the Nomad version from the guest'
elif ! printf '%s\n' "$guest_version" | grep -q "v${NOMAD_VERSION}"; then
  fail "running Nomad does not match the pin in versions.env"
fi

# --- server ----------------------------------------------------------------

heading 'Server'
if [ -n "$leader" ]; then
  ok "raft leader: ${leader}"
else
  fail 'no raft leader; the server is not healthy'
fi

# --- clients ---------------------------------------------------------------

heading 'Client nodes'
printf '  %-10s %-9s %-8s %-10s %s\n' 'NAME' 'CLASS' 'STATUS' 'ELIGIBLE' 'HEALTHY DRIVERS'

node_rows=$(printf '%s' "$nodes_json" | jq -r '
  sort_by(.Name)[]
  | [ .Name, (.NodeClass // "-"), .Status, .SchedulingEligibility,
      ( (.Drivers // {}) | to_entries
        | map(select(.value.Healthy)) | map(.key) | sort | join(",")
        | if . == "" then "-" else . end )
    ] | @tsv' 2>/dev/null || true)

if [ -z "$node_rows" ]; then
  fail 'no client nodes registered'
else
  while IFS="$(printf '\t')" read -r name class status eligible drivers; do
    [ -n "$name" ] || continue
    printf '  %-10s %-9s %-8s %-10s %s\n' "$name" "$class" "$status" "$eligible" "$drivers"
  done <<EOF
$node_rows
EOF
fi

count_of() {
  printf '%s' "$nodes_json" | jq -r "$1" 2>/dev/null || printf '0'
}

ready_count=$(count_of '[.[] | select(.Status == "ready")] | length')
data_count=$(count_of '[.[] | select(.NodeClass == "data")] | length')
compute_count=$(count_of '[.[] | select(.NodeClass == "compute")] | length')
docker_count=$(count_of '[.[] | select((.Drivers.docker.Healthy // false) == true)] | length')

if [ "$ready_count" -eq "$EXPECTED_CLIENTS" ]; then
  ok "${ready_count} client(s) ready"
else
  fail "expected ${EXPECTED_CLIENTS} ready clients, found ${ready_count}"
fi

if [ "$docker_count" -eq "$EXPECTED_CLIENTS" ]; then
  ok "docker driver healthy on ${docker_count} client(s)"
else
  fail "docker driver healthy on only ${docker_count}/${EXPECTED_CLIENTS} clients"
fi

# --- placement is actually constrained -------------------------------------
#
# Three clients only mean something if they are not interchangeable. Assert
# the data/compute split, because every later placement constraint depends on
# it and a silent collapse to three identical nodes would make those
# constraints decorative without failing anything.

heading 'Placement topology'
info "  node_class=data:    ${data_count}"
info "  node_class=compute: ${compute_count}"

[ "$data_count" -eq 1 ] || fail "expected exactly 1 data node, found ${data_count}"
[ "$compute_count" -eq 2 ] || fail "expected exactly 2 compute nodes, found ${compute_count}"

# --- host volumes ----------------------------------------------------------
#
# The volumes must be fingerprinted by the scheduler, not merely present on
# disk. A directory that exists but was never registered would let a Postgres
# jobspec fail placement for reasons that look unrelated to storage.

heading 'Static host volumes'
data_node_id=$(printf '%s' "$nodes_json" | jq -r '.[] | select(.NodeClass == "data") | .ID' 2>/dev/null | head -n 1 || true)

if [ -z "$data_node_id" ]; then
  fail 'could not identify the data node'
else
  vol_names=$(nomad_api "/v1/node/${data_node_id}" 2>/dev/null \
    | jq -r '(.HostVolumes // {}) | keys | sort | join(", ")' 2>/dev/null || true)

  if printf '%s' "$vol_names" | grep -q 'pgdata' && printf '%s' "$vol_names" | grep -q 'redisdata'; then
    ok "on client-1 (data): ${vol_names}"
  else
    fail "the data node is missing pgdata/redisdata (fingerprinted: ${vol_names:-none})"
  fi

  # replaydata is declared on every client so the producer can run on
  # compute. pgdata and redisdata must still be data-node-only — that is
  # what pins Postgres and Redis.
  compute_ids=$(printf '%s' "$nodes_json" | jq -r '.[] | select(.NodeClass == "compute") | .ID')
  for nid in $compute_ids; do
    [ -n "$nid" ] || continue
    cvols=$(nomad_api "/v1/node/${nid}" 2>/dev/null \
      | jq -r '(.HostVolumes // {}) | keys | sort | join(",")' 2>/dev/null || true)
    if printf '%s' "$cvols" | grep -Eq 'pgdata|redisdata'; then
      fail "a compute node fingerprinted a stateful volume (${cvols}); Postgres could be placed there"
    fi
    if ! printf '%s' "$cvols" | grep -q 'replaydata'; then
      fail "a compute node has no replaydata volume; the producer cannot place"
    fi
  done
  ok 'compute nodes have replaydata only — stateful jobs still cannot land there'
fi

# --- result ----------------------------------------------------------------

heading 'Result'
if [ "$failures" -ne 0 ]; then
  err "cluster-status: ${failures} problem(s) found"
  exit 1
fi

ok 'cluster matches the expected shape: 1 server, 3 clients, 1 data + 2 compute'
