#!/usr/bin/env bash
set -Eeuo pipefail

# `make data` — download the datasets into ./data.
#
# Nothing downloaded here is ever committed. data/ is git-ignored in full, and
# this script asserts that before writing anything: discovering the rule had
# been removed *after* pulling 1.85M rows into a tracked directory would be a
# bad way to find out.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/python-env.sh
. "${script_dir}/python-env.sh"

cd "$REPO_ROOT"

heading 'Preflight'

# Refuse to download into a directory Git would track.
if in_git_repo; then
  if git check-ignore -q data/probe 2>/dev/null; then
    ok 'data/ is git-ignored'
  else
    die 'data/ is NOT git-ignored. Refusing to download datasets into a tracked directory.'
  fi
fi

free_gb=$(df -g "$REPO_ROOT" 2>/dev/null | awk 'NR==2 {print $4}')
if [ -n "$free_gb" ] && [ "$free_gb" -lt 3 ]; then
  warn "only ${free_gb} GB free; the card-transaction dataset alone is several hundred MB"
fi

ensure_python_env

heading 'Downloading'
"$VENV_PYTHON" "${REPO_ROOT}/ml/fetch_data.py" "$@"

heading 'Result'
if [ -d data ]; then
  du -h data/* 2>/dev/null | sed 's/^/  /' || true
fi

# The assignment's own check: after `make data`, git must still be clean.
if in_git_repo; then
  untracked=$(git status --porcelain data 2>/dev/null || true)
  if [ -n "$untracked" ]; then
    err 'downloaded data is visible to Git:'
    printf '%s\n' "$untracked" | sed 's/^/    /' >&2
    exit 1
  fi
  ok 'git status is clean: no dataset is tracked'
fi
