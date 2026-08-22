#!/usr/bin/env bash
set -Eeuo pipefail

# Shared constants and helpers for the cluster lifecycle scripts.
#
# Sourced by cluster-up.sh, cluster-down.sh, cluster-destroy.sh and
# cluster-status.sh. Everything here runs on the macOS/Linux host, not inside
# the guest.

cluster_common_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${cluster_common_dir}/../../scripts/common.sh"

# Lima instance name. Everything the cluster owns lives under this instance,
# so `limactl delete` is a complete teardown with nothing left behind.
LIMA_INSTANCE="nomad-cluster"

LIMA_TEMPLATE="${REPO_ROOT}/infra/lima/nomad-cluster.yaml"

# Where cluster-up.sh stages config files inside the guest before installing
# them to their real locations.
GUEST_STAGE_DIR="/tmp/nomad-cluster-stage"

# Nomad server API, as reached from the host through Lima's port forward.
NOMAD_ADDR_HOST="http://127.0.0.1:4646"

# Expected cluster shape. The verification helpers assert exactly this.
EXPECTED_CLIENTS=3

require_limactl() {
  if ! command -v limactl >/dev/null 2>&1; then
    die "limactl not found. Install Lima, then re-run. See: https://lima-vm.io/docs/installation/"
  fi
}

instance_exists() {
  limactl list --quiet 2>/dev/null | grep -qx "$LIMA_INSTANCE"
}

instance_status() {
  limactl list --format '{{.Status}}' "$LIMA_INSTANCE" 2>/dev/null | head -n 1
}

instance_running() {
  [ "$(instance_status)" = "Running" ]
}

# Run a command inside the guest. Output passes through unchanged so the
# caller sees the guest's own error messages rather than a wrapper's summary.
in_guest() {
  limactl shell "$LIMA_INSTANCE" -- "$@"
}

# Query the Nomad API from inside the guest. Going through the guest rather
# than the host port forward means these checks work even before forwarding
# has settled, and they need no tooling on the host.
nomad_api() {
  in_guest curl -fsS "http://127.0.0.1:4646$1"
}

# Number of client nodes currently in the `ready` state.
ready_client_count() {
  nomad_api /v1/nodes 2>/dev/null \
    | in_guest jq -r '[.[] | select(.Status == "ready")] | length' 2>/dev/null \
    || printf '0'
}

# Block until the expected number of clients is ready, or fail with the
# agent logs rather than a bare timeout.
wait_for_cluster() {
  local timeout="${1:-120}"
  local deadline count last=-1

  deadline=$(( $(date +%s) + timeout ))

  while :; do
    count=$(ready_client_count)
    [ -n "$count" ] || count=0

    if [ "$count" != "$last" ]; then
      info "  ${count}/${EXPECTED_CLIENTS} client(s) ready"
      last="$count"
    fi

    if [ "$count" -ge "$EXPECTED_CLIENTS" ]; then
      return 0
    fi

    if [ "$(date +%s)" -ge "$deadline" ]; then
      err "only ${count}/${EXPECTED_CLIENTS} clients became ready within ${timeout}s"
      err "recent client agent logs:"
      in_guest sudo journalctl -u 'nomad-client@*' --no-pager -n 40 >&2 || true
      return 1
    fi

    sleep 2
  done
}
