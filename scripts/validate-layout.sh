#!/usr/bin/env bash
set -Eeuo pipefail

# Asserts that the repository scaffold is intact.
#
# Reports every missing path before exiting, rather than stopping at the first
# one, so that a single run tells you everything that needs fixing.
#
# This checks structure only. It deliberately does not check that anything has
# been implemented: a passing run means the scaffold exists, not that the
# platform works.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

cd "$REPO_ROOT"

failures=0
warnings=0

fail() {
  err "$*"
  failures=$((failures + 1))
}

soft_fail() {
  warn "$*"
  warnings=$((warnings + 1))
}

require_file() {
  [ -f "$1" ] || fail "missing file: $1"
}

require_dir() {
  [ -d "$1" ] || fail "missing directory: $1"
}

require_executable() {
  if [ ! -f "$1" ]; then
    fail "missing file: $1"
  elif [ ! -x "$1" ]; then
    fail "not executable: $1 (run: chmod +x $1)"
  fi
}

# --- planning documents -----------------------------------------------------
#
# These are the highest-weighted artifacts in the project. Losing one silently
# is a real risk, so their existence is asserted rather than assumed.

require_file README.md
require_file ADRs.md
require_file AGENTS.md
require_file docs/acceptance.md
require_file docs/architecture.md
require_file docs/assumptions.md

# --- agent guardrails -------------------------------------------------------

require_file .cursor/rules/platform-assignment.mdc

# --- command interface and version pins -------------------------------------

require_file Makefile
require_file versions.env

# --- repository configuration -----------------------------------------------

require_file .gitignore
require_file .gitattributes
require_file .editorconfig
require_file .dockerignore

# --- top-level scaffold directories -----------------------------------------

require_dir docs
require_dir scripts
require_dir infra
require_dir services
require_dir ml
require_dir producer
require_dir load
require_dir db
require_dir tests

# --- nested scaffold directories --------------------------------------------

require_dir infra/nomad
require_dir infra/jobs
require_dir infra/traefik
require_dir infra/prometheus
require_dir infra/grafana
require_dir infra/scripts

require_dir services/batch-scorer
require_dir services/fraud-scorer
require_dir services/shared

require_dir ml/artifacts
require_dir ml/fixtures

require_dir db/migrations

require_dir tests/integration
require_dir tests/parity
require_dir tests/failure

# --- validation scripts, which must also be executable ----------------------

require_file scripts/common.sh
require_executable scripts/doctor.sh
require_executable scripts/not-implemented.sh
require_executable scripts/validate-layout.sh
require_executable scripts/validate-pins.sh
require_executable scripts/validate-shell.sh

# --- the confidential assignment reference must stay out of Git -------------
#
# Only the ignore rule is asserted. The reference file itself is not required
# to exist, so this check passes in CI and on a clone that never received it.

check_ignored() {
  local path="$1"
  if git check-ignore -q "$path"; then
    return 0
  fi
  return 1
}

if in_git_repo; then
  if check_ignored "docs/reference/example-assignment.md"; then
    ok "docs/reference/ is covered by .gitignore"
  else
    fail "docs/reference/ is NOT covered by .gitignore; the confidential assignment could be committed"
  fi

  # The directory in this working tree is spelled `docs/references/` (plural).
  # An ignore rule that only covers the singular spelling would pass the check
  # above while leaving the real file exposed, so both spellings are asserted.
  if check_ignored "docs/references/example-assignment.md"; then
    ok "docs/references/ is covered by .gitignore"
  else
    fail "docs/references/ is NOT covered by .gitignore; the confidential assignment could be committed"
  fi

  # Ignoring a path does not untrack a file that is already in the index.
  # This is a warning rather than a failure because removing it from the index
  # is a deliberate history-affecting decision for a human to make.
  tracked_reference=$(git ls-files -- 'docs/reference/' 'docs/references/' || true)
  if [ -n "$tracked_reference" ]; then
    soft_fail "the assignment reference is still TRACKED by Git despite the ignore rule:"
    while IFS= read -r tracked; do
      [ -n "$tracked" ] || continue
      warn "  ${tracked}"
    done <<EOF
$tracked_reference
EOF
    warn "  ignore rules do not apply to already-tracked files; run: git rm --cached <path>"
  fi
else
  soft_fail "not a Git working tree; skipped the .gitignore coverage checks"
fi

# --- result -----------------------------------------------------------------

if [ "$failures" -ne 0 ]; then
  err "validate-layout: ${failures} problem(s) found"
  exit 1
fi

if [ "$warnings" -ne 0 ]; then
  ok "validate-layout: scaffold is intact (${warnings} warning(s) above)"
else
  ok "validate-layout: scaffold is intact"
fi
