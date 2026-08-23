#!/usr/bin/env bash
set -Eeuo pipefail

# Shared helpers for this repository's validation and diagnostic scripts.
#
# Deliberately small. It exists only to remove duplication that is genuinely
# repeated across scripts/: locating the repository root, printing in one
# consistent format, and reading the version pins. This is not a shell
# framework and should not grow into one.
#
# Compatibility target is Bash 3.2, which is what macOS ships. That rules out
# associative arrays, `mapfile`/`readarray`, and `${var^^}`.

# Resolve the repository root from this file's own location so that the
# scripts work regardless of the caller's working directory.
COMMON_SH_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "${COMMON_SH_DIR}/.." && pwd)
VERSIONS_FILE="${REPO_ROOT}/versions.env"

# The version keys this milestone expects, in display order. Both
# validate-pins.sh and doctor.sh read this list so the two can never disagree
# about which pins exist.
EXPECTED_VERSION_KEYS="NOMAD_VERSION TRAEFIK_VERSION POSTGRES_VERSION REDIS_VERSION PROMETHEUS_VERSION GRAFANA_VERSION GO_VERSION PYTHON_VERSION"

info() { printf '%s\n' "$*"; }
ok() { printf 'ok    %s\n' "$*"; }
note() { printf 'note  %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*" >&2; }
err() { printf 'ERROR %s\n' "$*" >&2; }

die() {
  err "$*"
  exit 1
}

# Print a section heading with a stable, greppable shape.
heading() {
  printf '\n== %s ==\n' "$*"
}

# Read a single pinned value from versions.env without sourcing the file.
# Used by callers that need one value and should not import the whole set.
# Prints nothing and returns non-zero when the key is absent.
pin_value() {
  local key="$1"
  [ -f "$VERSIONS_FILE" ] || return 1
  sed -n "s/^${key}=\\(.*\\)\$/\\1/p" "$VERSIONS_FILE" | head -n 1
}

# Export every pin as an environment variable. versions.env is constrained to
# plain KEY=value assignments precisely so that sourcing it cannot execute
# anything; validate-pins.sh enforces that constraint.
load_versions() {
  [ -f "$VERSIONS_FILE" ] || die "versions.env not found at ${VERSIONS_FILE}"
  set -a
  # shellcheck disable=SC1090
  . "$VERSIONS_FILE"
  set +a
}

# True when the current directory is inside a Git working tree. Checks that
# need Git degrade to a warning rather than a failure when it is not, so the
# scripts remain usable from an exported tarball.
in_git_repo() {
  git rev-parse --git-dir >/dev/null 2>&1
}
