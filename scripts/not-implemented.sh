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
  build)
    milestone='building the service and producer artifacts'
    ;;
  demo)
    milestone='the documented end-to-end demonstration'
    ;;
  up | down | destroy | deploy | data | train | test)
    # These were reserved and are now implemented in infra/scripts/. Reaching
    # this branch means a Makefile recipe still points here by mistake.
    printf 'ERROR: make %s is implemented; this script should no longer be called for it.\n' "$target" >&2
    exit 2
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
