#!/usr/bin/env bash
set -Eeuo pipefail

# `make test` — the few tests worth having.
#
# The brief asks for "a few tests on the parts you consider risky", not
# coverage. The risky parts, in order:
#
#   1. Model parity. The classifier is implemented twice — fitted by
#      scikit-learn, evaluated by hand in Go — and drift between the two
#      produces confident wrong answers rather than errors. This is the single
#      highest-value test in the repository.
#   2. Idempotent chunk re-scoring after a simulated worker death.  (pending)
#   3. Dedup on a repeated trans_num.                                (pending)
#   4. Graceful-shutdown ack behaviour.                              (pending)
#
# Items 2-4 arrive with the services they test. Nothing here needs a cluster:
# these run offline against committed artifacts.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

cd "$REPO_ROOT"

command -v go >/dev/null 2>&1 || die 'go not found. Run `make doctor`.'

# The parity test reads committed artifacts. Without them it would skip or fail
# for the wrong reason, so say so plainly instead.
if [ ! -f ml/artifacts/agnews.json ] || [ ! -f ml/fixtures/agnews_parity.json ]; then
  die 'model artifacts missing. Run `make data && make train` first.'
fi

heading 'go vet'
go vet ./...
ok 'vet clean'

heading 'go test'
go test ./... "$@"

heading 'Result'
ok 'tests passed'
