#!/usr/bin/env bash
set -Eeuo pipefail

# Brings up the Nomad cluster: one Lima VM running one Nomad server and three
# Nomad client agents.
#
# Idempotent. Running it against an already-running cluster re-stages the
# configuration and re-runs the provisioner, which converges rather than
# duplicating. That is what makes it safe to re-run after a partial failure.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

# Free disk the host should have before creating a 20GiB sparse VM disk plus
# the guest image download.
MIN_FREE_GB=12

check_host_disk() {
  local free_gb
  free_gb=$(df -g "$REPO_ROOT" 2>/dev/null | awk 'NR==2 {print $4}')
  [ -n "$free_gb" ] || return 0

  if [ "$free_gb" -lt "$MIN_FREE_GB" ]; then
    warn "only ${free_gb} GB free on this volume; ${MIN_FREE_GB} GB recommended."
    warn "The VM disk is sparse, but it cannot grow past the host's free space."
    warn "If provisioning fails with a write error, free space and re-run."
  else
    ok "host disk: ${free_gb} GB free"
  fi
}

create_or_start_instance() {
  if ! instance_exists; then
    heading "Creating Lima instance '${LIMA_INSTANCE}'"
    info 'First run downloads an Ubuntu cloud image; expect several minutes.'
    limactl start --name="$LIMA_INSTANCE" --tty=false "$LIMA_TEMPLATE"
    return 0
  fi

  if instance_running; then
    ok "Lima instance '${LIMA_INSTANCE}' is already running"
    return 0
  fi

  heading "Starting existing Lima instance '${LIMA_INSTANCE}'"
  limactl start --tty=false "$LIMA_INSTANCE"
}

stage_files() {
  heading 'Staging cluster configuration into the guest'

  in_guest rm -rf "$GUEST_STAGE_DIR"
  in_guest mkdir -p "$GUEST_STAGE_DIR"

  limactl copy \
    "${REPO_ROOT}/infra/nomad/server.hcl" \
    "${REPO_ROOT}/infra/nomad/client-1.hcl" \
    "${REPO_ROOT}/infra/nomad/client-2.hcl" \
    "${REPO_ROOT}/infra/nomad/client-3.hcl" \
    "${REPO_ROOT}/infra/nomad/checksums.txt" \
    "${REPO_ROOT}/infra/nomad/systemd/nomad-server.service" \
    "${REPO_ROOT}/infra/nomad/systemd/nomad-client@.service" \
    "${REPO_ROOT}/infra/scripts/provision-vm.sh" \
    "${LIMA_INSTANCE}:${GUEST_STAGE_DIR}/"

  in_guest chmod +x "${GUEST_STAGE_DIR}/provision-vm.sh"
  ok 'configuration staged'
}

provision() {
  heading "Provisioning Nomad ${NOMAD_VERSION} inside the guest"
  in_guest env \
    NOMAD_VERSION="$NOMAD_VERSION" \
    STAGE_DIR="$GUEST_STAGE_DIR" \
    bash "${GUEST_STAGE_DIR}/provision-vm.sh"
}

main() {
  require_limactl
  load_versions

  heading 'Preflight'
  check_host_disk
  ok "target Nomad version: ${NOMAD_VERSION}"

  create_or_start_instance
  stage_files
  provision

  heading 'Waiting for client agents to register'
  wait_for_cluster 120

  heading 'Cluster is up'
  "${script_dir}/cluster-status.sh"

  info ''
  info "  Nomad UI and API:  ${NOMAD_ADDR_HOST}"
  info "  From the host:     export NOMAD_ADDR=${NOMAD_ADDR_HOST}"
  info '  Without the CLI:   make cluster-status'
  info '  Shell into the VM: limactl shell nomad-cluster'
}

main "$@"
