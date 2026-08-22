#!/usr/bin/env bash
set -Eeuo pipefail

# Creates and reuses the offline training virtualenv.
#
# This Python never ships. No service image contains an interpreter and nothing
# in the cluster imports scikit-learn; the models cross into Go as JSON
# (ADR-001). The venv exists only so `make data` and `make train` are
# reproducible on a developer machine.
#
# .venv/ is git-ignored. Callers source the activation themselves or invoke
# "$VENV_PYTHON" directly.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

VENV_DIR="${REPO_ROOT}/.venv"
VENV_PYTHON="${VENV_DIR}/bin/python"
REQUIREMENTS="${REPO_ROOT}/ml/requirements.txt"
STAMP="${VENV_DIR}/.requirements.sha256"

ensure_python_env() {
  command -v python3 >/dev/null 2>&1 || die 'python3 not found. Run `make doctor`.'
  [ -f "$REQUIREMENTS" ] || die "missing ${REQUIREMENTS}"

  local want
  want=$(sha256sum "$REQUIREMENTS" 2>/dev/null | cut -d' ' -f1 \
    || shasum -a 256 "$REQUIREMENTS" | cut -d' ' -f1)

  # Reuse the venv only when requirements.txt has not changed since it was
  # built. Comparing a hash rather than just checking for the directory means
  # editing a pin actually reinstalls, instead of leaving a stale environment
  # that quietly disagrees with the file.
  if [ -x "$VENV_PYTHON" ] && [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$want" ]; then
    ok "python env up to date ($("$VENV_PYTHON" --version 2>&1))"
    return 0
  fi

  if [ ! -x "$VENV_PYTHON" ]; then
    info "creating virtualenv in .venv"
    python3 -m venv "$VENV_DIR"
  fi

  info 'installing pinned training dependencies (first run downloads ~1 GB)'
  "$VENV_PYTHON" -m pip install --quiet --upgrade pip
  "$VENV_PYTHON" -m pip install --quiet --requirement "$REQUIREMENTS"

  printf '%s\n' "$want" > "$STAMP"
  ok "python env ready ($("$VENV_PYTHON" --version 2>&1))"
}
