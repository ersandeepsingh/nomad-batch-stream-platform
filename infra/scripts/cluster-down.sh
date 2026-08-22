#!/usr/bin/env bash
set -Eeuo pipefail

# Stops the cluster without destroying anything.
#
# `down` is deliberately distinct from `destroy`: this stops the VM, so the
# guest disk, the Nomad data directories, and the static host volumes with
# PostgreSQL and Redis state all survive. `make up` afterwards resumes the
# same cluster rather than building a new one.
#
# Use `make destroy` when you actually want the state gone.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

require_limactl

if ! instance_exists; then
  ok "Lima instance '${LIMA_INSTANCE}' does not exist; nothing to stop"
  exit 0
fi

current_status=$(instance_status)
if [ "$current_status" != "Running" ]; then
  ok "Lima instance '${LIMA_INSTANCE}' is already '${current_status:-stopped}'"
  exit 0
fi

heading "Stopping '${LIMA_INSTANCE}'"

# Ask the agents to shut down cleanly first. Nomad servers hold raft state and
# clients hold allocation state; stopping the VM out from under them works but
# leaves an unclean shutdown in the logs for no reason.
info 'stopping Nomad agents'
in_guest sudo systemctl stop 'nomad-client@*.service' >/dev/null 2>&1 || true
in_guest sudo systemctl stop nomad-server.service >/dev/null 2>&1 || true

limactl stop "$LIMA_INSTANCE"

ok "cluster stopped; durable state is preserved"
info ''
info '  Resume with:  make up'
info '  Discard with: make destroy'
