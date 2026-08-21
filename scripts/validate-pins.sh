#!/usr/bin/env bash
set -Eeuo pipefail

# Validates versions.env: the pins must be complete, exact and non-floating.
#
# This reads the file as text rather than sourcing it. Sourcing would collapse
# a duplicated key into a single value and hide the duplicate, and it would
# also mean a malformed file executed before it was checked. Everything here
# is offline: no release lookups, no registry queries, no network at all.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

failures=0

fail() {
  err "$*"
  failures=$((failures + 1))
}

[ -f "$VERSIONS_FILE" ] || die "versions.env not found at ${VERSIONS_FILE}"

# Strip comments and blank lines, leaving only assignments.
assignments=$(sed -e 's/[[:space:]]*#.*$//' -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d' "$VERSIONS_FILE")

if [ -z "$assignments" ]; then
  die "versions.env contains no version assignments"
fi

# --- every line must be a plain KEY=value assignment ------------------------
#
# versions.env is sourced by common.sh, so anything that is not a literal
# assignment is both a validation failure and a code-execution risk.

while IFS= read -r line; do
  case "$line" in
    *'$('* | *'`'*)
      fail "versions.env line uses command substitution: ${line}"
      continue
      ;;
  esac
  if ! printf '%s\n' "$line" | grep -Eq '^[A-Z][A-Z0-9_]*=[^[:space:]]+$'; then
    fail "versions.env line is not a plain KEY=value assignment: ${line}"
  fi
done <<EOF
$assignments
EOF

keys=$(printf '%s\n' "$assignments" | cut -d= -f1)

# --- no duplicate keys ------------------------------------------------------

duplicates=$(printf '%s\n' "$keys" | sort | uniq -d)
if [ -n "$duplicates" ]; then
  while IFS= read -r dup; do
    [ -n "$dup" ] || continue
    fail "duplicate version key: ${dup}"
  done <<EOF
$duplicates
EOF
fi

# --- the key set must be exactly the one this milestone defines -------------

for key in $EXPECTED_VERSION_KEYS; do
  count=$(printf '%s\n' "$keys" | grep -c "^${key}\$" || true)
  if [ "$count" -eq 0 ]; then
    fail "missing required version key: ${key}"
  elif [ "$count" -gt 1 ]; then
    fail "version key ${key} appears ${count} times; expected exactly once"
  fi
done

while IFS= read -r key; do
  [ -n "$key" ] || continue
  matched=0
  for expected in $EXPECTED_VERSION_KEYS; do
    if [ "$key" = "$expected" ]; then
      matched=1
      break
    fi
  done
  if [ "$matched" -eq 0 ]; then
    fail "unexpected version key for this milestone: ${key}"
  fi
done <<EOF
$keys
EOF

# --- each value must be an exact, released version --------------------------
#
# "Exact" is project-specific, not universally semver. PostgreSQL has used a
# two-component MAJOR.MINOR scheme since version 10, so 17.11 is a complete
# pin and requiring a third component would be wrong. Everything else here
# does use MAJOR.MINOR.PATCH, and for those a two-component value would be an
# incomplete pin that floats at the patch level. Encoding the difference is
# what lets this check reject `NOMAD_VERSION=1.10` while accepting
# `POSTGRES_VERSION=17.11`.

expected_version_shape() {
  case "$1" in
    POSTGRES_VERSION) printf '^[0-9]+\\.[0-9]+$' ;;
    *) printf '^[0-9]+\\.[0-9]+\\.[0-9]+$' ;;
  esac
}

describe_version_shape() {
  case "$1" in
    POSTGRES_VERSION) printf 'MAJOR.MINOR' ;;
    *) printf 'MAJOR.MINOR.PATCH' ;;
  esac
}

validate_value() {
  local key="$1"
  local value="$2"
  local lowered

  if [ -z "$value" ]; then
    fail "${key} has an empty value"
    return
  fi

  # Compare case-insensitively without ${var,,}, which needs Bash 4.
  lowered=$(printf '%s\n' "$value" | tr '[:upper:]' '[:lower:]')

  case "$lowered" in
    latest)
      fail "${key} is 'latest'; floating tags defeat the point of pinning"
      return
      ;;
    stable | main | master | edge | rolling)
      fail "${key} is the floating tag '${value}'; pin an exact version"
      return
      ;;
  esac

  case "$value" in
    *'*'* | *'?'* | *'['*)
      fail "${key} contains a wildcard: ${value}"
      return
      ;;
  esac

  case "$lowered" in
    *-alpha* | *-beta* | *-rc* | *-pre* | *-dev* | *-snapshot* | *+*)
      fail "${key} looks like a pre-release: ${value}"
      return
      ;;
  esac

  # Catch-all: exact numeric components in the shape this project uses. Also
  # rejects `1.10.x`, trailing suffixes, and anything the specific checks above
  # did not name.
  if ! printf '%s\n' "$value" | grep -Eq "$(expected_version_shape "$key")"; then
    fail "${key} is not an exact $(describe_version_shape "$key") version: ${value}"
    return
  fi
}

for key in $EXPECTED_VERSION_KEYS; do
  value=$(printf '%s\n' "$assignments" | sed -n "s/^${key}=\\(.*\\)\$/\\1/p" | head -n 1)
  # A missing key was already reported above; do not report it twice.
  if printf '%s\n' "$keys" | grep -q "^${key}\$"; then
    validate_value "$key" "$value"
  fi
done

if [ "$failures" -ne 0 ]; then
  err "validate-pins: ${failures} problem(s) found in versions.env"
  exit 1
fi

ok "validate-pins: $(printf '%s\n' "$keys" | grep -c . ) pins are exact, complete and non-floating"
