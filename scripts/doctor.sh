#!/usr/bin/env bash
set -Eeuo pipefail

# Diagnoses the local toolchain. Diagnosis only.
#
# This script never installs, upgrades, configures or starts anything. It does
# not invoke a package manager, it does not pipe a remote script into a shell,
# and it does not start Docker, Vagrant or Nomad. Every command it runs is a
# version query against a binary that is already present. Managing your own
# machine is your business; this only tells you what is missing.
#
# It checks every tool before reporting, so one run lists all missing
# dependencies together rather than making you fix them one at a time.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

TOOLS="bash make git curl jq docker vagrant nomad go python3"

# Version query per tool. All of these are local, read-only and daemon-free:
# `docker --version` reports the client build without contacting the daemon,
# and `nomad version` does not start or contact an agent.
tool_version() {
  case "$1" in
    bash) bash --version 2>/dev/null | head -n 1 ;;
    make) make --version 2>/dev/null | head -n 1 ;;
    git) git --version 2>/dev/null | head -n 1 ;;
    curl) curl --version 2>/dev/null | head -n 1 ;;
    jq) jq --version 2>/dev/null | head -n 1 ;;
    docker) docker --version 2>/dev/null | head -n 1 ;;
    vagrant) vagrant --version 2>/dev/null | head -n 1 ;;
    nomad) nomad version 2>/dev/null | head -n 1 ;;
    go) go version 2>/dev/null | head -n 1 ;;
    python3) python3 --version 2>&1 | head -n 1 ;;
    *) printf '' ;;
  esac
}

# Which milestone first needs the tool. Everything in the "now" group is
# required by `make validate`; the rest is required by later milestones but is
# still reported so that a missing dependency is discovered on day one rather
# than halfway through a bring-up.
# Plain ASCII only: LC_ALL=C is exported by the Makefile, and printf pads by
# bytes rather than characters, so a multibyte dash here would silently skew
# the column alignment below.
tool_milestone() {
  case "$1" in
    bash | make | git) printf 'now - make validate' ;;
    curl | jq) printf 'later - demos and verification commands' ;;
    docker) printf 'later - make build, container images' ;;
    vagrant) printf 'later - make up, local cluster VMs' ;;
    nomad) printf 'later - make deploy, driving the cluster' ;;
    go) printf 'later - make build, both services' ;;
    python3) printf 'later - make data and make train' ;;
    *) printf 'unknown' ;;
  esac
}

# Reduce a version string to its MAJOR.MINOR prefix, ignoring surrounding
# text. `go version go1.23.3 darwin/arm64`, `Python 3.9.6` and a bare pin like
# `1.26.7` all reduce to their first two numeric components.
major_minor() {
  printf '%s\n' "$1" | sed -n 's/^[^0-9]*\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1
}

# Where to read about installing it. Printed as guidance only; nothing here is
# executed and no network request is made.
tool_reference() {
  case "$1" in
    bash) printf 'https://www.gnu.org/software/bash/' ;;
    make) printf 'https://www.gnu.org/software/make/' ;;
    git) printf 'https://git-scm.com/downloads' ;;
    curl) printf 'https://curl.se/download.html' ;;
    jq) printf 'https://jqlang.github.io/jq/download/' ;;
    docker) printf 'https://docs.docker.com/get-docker/' ;;
    vagrant) printf 'https://developer.hashicorp.com/vagrant/install' ;;
    nomad) printf 'https://developer.hashicorp.com/nomad/install' ;;
    go) printf 'https://go.dev/dl/' ;;
    python3) printf 'https://www.python.org/downloads/' ;;
    *) printf '-' ;;
  esac
}

load_versions

heading 'Selected runtime versions (versions.env)'
printf '  %-12s %-10s %s\n' 'COMPONENT' 'SELECTED' 'WHERE IT RUNS'
printf '  %-12s %-10s %s\n' 'Nomad' "${NOMAD_VERSION}" 'host tool and cluster agents'
printf '  %-12s %-10s %s\n' 'Go' "${GO_VERSION}" 'build toolchain'
printf '  %-12s %-10s %s\n' 'Python' "${PYTHON_VERSION}" 'offline training only'
printf '  %-12s %-10s %s\n' 'Traefik' "${TRAEFIK_VERSION}" 'container image, not a host tool'
printf '  %-12s %-10s %s\n' 'PostgreSQL' "${POSTGRES_VERSION}" 'container image, not a host tool'
printf '  %-12s %-10s %s\n' 'Redis' "${REDIS_VERSION}" 'container image, not a host tool'
printf '  %-12s %-10s %s\n' 'Prometheus' "${PROMETHEUS_VERSION}" 'container image, not a host tool'
printf '  %-12s %-10s %s\n' 'Grafana' "${GRAFANA_VERSION}" 'container image, not a host tool'

heading 'Locally detected tools'
printf '  %-8s %-9s %s\n' 'STATUS' 'TOOL' 'DETECTED LOCALLY'

missing=''
missing_count=0
checked_count=0
detected_go=''
detected_python=''

for tool in $TOOLS; do
  checked_count=$((checked_count + 1))
  if command -v "$tool" >/dev/null 2>&1; then
    version=$(tool_version "$tool" || true)
    [ -n "$version" ] || version='(present; version query returned nothing)'
    printf '  %-8s %-9s %s\n' 'ok' "$tool" "$version"
    case "$tool" in
      go) detected_go="$version" ;;
      python3) detected_python="$version" ;;
    esac
  else
    printf '  %-8s %-9s %s\n' 'MISSING' "$tool" '-'
    missing="${missing} ${tool}"
    missing_count=$((missing_count + 1))
  fi
done

# Advisory only, never fatal. A patch-level difference between the host
# toolchain and the pins is expected and fine. A MINOR-level gap is worth
# surfacing, because otherwise a row reading `ok  go` sits directly beneath a
# pin several releases ahead of it and nobody notices until a build fails on a
# language feature that does not exist locally.
skew_notes=''

record_skew() {
  local label="$1" detected="$2" pinned="$3" detected_mm pinned_mm
  [ -n "$detected" ] || return 0
  detected_mm=$(major_minor "$detected")
  pinned_mm=$(major_minor "$pinned")
  [ -n "$detected_mm" ] && [ -n "$pinned_mm" ] || return 0
  if [ "$detected_mm" != "$pinned_mm" ]; then
    skew_notes="${skew_notes}${label} local ${detected_mm}.x vs pinned ${pinned_mm}.x
"
  fi
}

record_skew 'Go:' "$detected_go" "$GO_VERSION"
record_skew 'Python:' "$detected_python" "$PYTHON_VERSION"

# The selected pins describe what runs inside the VMs and container images.
# The host toolchain only has to be close enough to build and drive them, so a
# patch-level difference in the local Go or Python is expected and fine.
heading 'Note on version matching'
info '  The SELECTED column above is the version this project pins for the cluster'
info '  and for container images. Your locally detected Go and Python do not need to'
info '  match those pins exactly; they are used for local builds and offline'
info '  training, not for what ships. A different patch release is not a problem.'

if [ -n "$skew_notes" ]; then
  info ''
  info '  Minor-version skew detected between the local toolchain and the pins.'
  info '  Not an error, but worth knowing before a build fails on something that'
  info '  does not exist in your local release:'
  info ''
  while IFS= read -r skew; do
    [ -n "$skew" ] || continue
    printf '    %s\n' "$skew"
  done <<EOF
$skew_notes
EOF
fi

if [ "$missing_count" -eq 0 ]; then
  heading 'Result'
  ok "all ${checked_count} tool checks passed; nothing is missing"
  exit 0
fi

heading 'Missing dependencies'
printf '  %-9s %-44s %s\n' 'TOOL' 'FIRST NEEDED' 'REFERENCE'
for tool in $missing; do
  printf '  %-9s %-44s %s\n' "$tool" "$(tool_milestone "$tool")" "$(tool_reference "$tool")"
done

info ''
info '  This script does not install anything. Install the tools above with'
info '  whatever you normally use to manage this machine, then re-run `make doctor`.'

err "doctor: ${missing_count} dependency/dependencies missing:${missing}"
exit 1
