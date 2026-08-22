#!/usr/bin/env bash
set -Eeuo pipefail

# `make train` — fit the models and export committed JSON artifacts.
#
# The artifacts under ml/artifacts/ ARE committed (unlike the datasets), so a
# clean checkout can build and run the services without needing to retrain or
# reach an object store. See interpretation I5 in docs/acceptance.md.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/python-env.sh
. "${script_dir}/python-env.sh"

cd "$REPO_ROOT"

[ -f data/agnews_train.parquet ] || die 'data/agnews_train.parquet not found. Run `make data` first.'

ensure_python_env

heading 'Training AG News classifier'
"$VENV_PYTHON" "${REPO_ROOT}/ml/train_agnews.py"

if [ -f data/card_train.parquet ]; then
  heading 'Training fraud classifier'
  "$VENV_PYTHON" "${REPO_ROOT}/ml/train_fraud.py"
else
  heading 'Fraud classifier'
  note 'data/card_train.parquet not present; run `make data` to include it'
fi

heading 'Artifacts'
ls -lh ml/artifacts/*.json 2>/dev/null | awk '{print "  "$9"  "$5}' || true
ls -lh ml/fixtures/*.json 2>/dev/null | awk '{print "  "$9"  "$5}' || true

info ''
info '  These artifacts are committed. Run `make test` to assert the Go'
info '  implementation reproduces scikit-learn on the parity fixture.'
