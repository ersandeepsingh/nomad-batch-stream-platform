#!/usr/bin/env bash
set -Eeuo pipefail

# Fails a reserved Make target with a useful explanation.
#
# The point of this script is that an unfinished target must never exit 0.
# A placeholder returning success would let `make deploy` or `make test`
# appear to pass in a terminal transcript, which is a worse failure mode than
# having no target at all. Exit status 2 distinguishes "reserved" from the
# status 1 that a genuine validation failure uses.

target="${1:-}"

if [ -z "$target" ]; then
  printf 'ERROR: not-implemented.sh requires a target name argument.\n' >&2
  exit 2
fi

case "$target" in
  data)
    milestone='dataset download into ./data, never committed to the repository'
    ;;
  train)
    milestone='reproducible model training and versioned JSON export into ./ml/artifacts'
    ;;
  build)
    milestone='building the service and producer artifacts'
    ;;
  test)
    milestone='unit, parity, integration and failure tests'
    ;;
  up)
    milestone='provisioning and starting the local Nomad environment'
    ;;
  deploy)
    milestone='running schema migrations and deploying the platform jobs'
    ;;
  demo)
    milestone='the documented end-to-end demonstration'
    ;;
  down)
    milestone='stopping workloads while leaving durable data intact'
    ;;
  destroy)
    milestone='explicitly destroying the local environment and its state'
    ;;
  *)
    printf 'ERROR: %s is not a recognised reserved target.\n' "$target" >&2
    printf 'Run `make help` for the list of implemented and reserved targets.\n' >&2
    exit 2
    ;;
esac

printf 'ERROR: make %s is reserved but not implemented yet.\n' "$target" >&2
printf 'Milestone: %s.\n' "$milestone" >&2
printf 'Run `make help` to see which targets are implemented today.\n' >&2

exit 2
