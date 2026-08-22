#!/usr/bin/env bash
set -Eeuo pipefail

# Destroys the local environment and everything in it.
#
# This deletes the Lima instance, which takes the guest disk with it: the
# Nomad data directories, the raft state, and the static host volumes holding
# PostgreSQL and Redis data. That is the point — `destroy` is how you get back
# to a genuinely clean checkout state to prove bring-up works from nothing.
#
# It is deliberately louder than `down` and `clean`:
#   down    - stop workloads, keep durable data
#   clean   - remove generated build output on the host
#   destroy - discard the environment and its state
#
# Refuses to run without confirmation unless FORCE=1 is set, because the
# difference between this and `down` is unrecoverable.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

require_limactl

if ! instance_exists; then
  ok "Lima instance '${LIMA_INSTANCE}' does not exist; nothing to destroy"
  exit 0
fi

heading "About to destroy '${LIMA_INSTANCE}'"
warn 'This deletes the VM and every byte of state inside it, including:'
warn '  - the Nomad server raft state'
warn '  - all client data directories'
warn '  - the static host volumes (PostgreSQL and Redis data)'
info ''
info 'To stop the cluster while keeping its data, use `make down` instead.'
info ''

if [ "${FORCE:-0}" != "1" ]; then
  # Read from the terminal rather than stdin so this still prompts when the
  # script is invoked from a Make recipe.
  if [ -t 0 ] || [ -r /dev/tty ]; then
    printf 'Type the instance name (%s) to confirm: ' "$LIMA_INSTANCE"
    if [ -r /dev/tty ]; then
      read -r reply < /dev/tty
    else
      read -r reply
    fi

    if [ "$reply" != "$LIMA_INSTANCE" ]; then
      die 'confirmation did not match; nothing was destroyed'
    fi
  else
    die 'refusing to destroy without a terminal to confirm on. Re-run with FORCE=1 if this is intentional.'
  fi
fi

heading 'Destroying'
limactl delete --force "$LIMA_INSTANCE"

ok 'environment destroyed'
info ''
info '  Rebuild from scratch with: make up'
