#!/usr/bin/env bash
set -Eeuo pipefail

# `make build` — build the service images inside the cluster VM.
#
# Built in the guest, not on the host. Nomad's docker driver pulls from the
# daemon inside the VM, so an image built on macOS would have to be exported,
# transferred and imported. Building where it runs skips all of that, and the
# guest is arm64 too so there is no cross-architecture concern.
#
# Images are tagged with a content-derived version rather than `latest`. That
# is what makes a rolling deploy demonstrable: v1 and v2 are distinct tags, and
# Nomad sees an actual change.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

GUEST_BUILD_DIR="/tmp/nomad-build"

require_limactl
instance_exists || die 'cluster does not exist. Run: make up'
[ "$(instance_status)" = "Running" ] || die 'cluster is not running. Run: make up'

load_versions

# The tag defaults to a hash of the things that actually change behaviour: the
# service source, the shared packages, and the model artifact. Two builds of
# identical inputs produce the same tag, so a redeploy of unchanged code is a
# no-op rather than a spurious new version.
default_tag() {
  {
    find "${REPO_ROOT}/services" -type f \( -name '*.go' -o -name 'Dockerfile' \) -print0 | sort -z | xargs -0 cat
    cat "${REPO_ROOT}/go.mod" "${REPO_ROOT}/go.sum" 2>/dev/null
    cat "${REPO_ROOT}/ml/artifacts/agnews.json" "${REPO_ROOT}/ml/artifacts/fraud.json" 2>/dev/null
  } | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-12
}

IMAGE_TAG="${IMAGE_TAG:-$(default_tag)}"

heading 'Build inputs'
info "  Go:  ${GO_VERSION}"
info "  tag: ${IMAGE_TAG}"

[ -f "${REPO_ROOT}/ml/artifacts/agnews.json" ] || \
  die 'ml/artifacts/agnews.json missing. Run `make data && make train` first.'
[ -f "${REPO_ROOT}/ml/artifacts/fraud.json" ] || \
  die 'ml/artifacts/fraud.json missing. Run `make data && make train` first.'

heading 'Staging build context'
in_guest rm -rf "$GUEST_BUILD_DIR"
in_guest mkdir -p "${GUEST_BUILD_DIR}/services" "${GUEST_BUILD_DIR}/ml/artifacts"

# tar over stdin rather than `limactl copy` per file: the services tree has
# nested directories and copy does not recurse usefully.
tar -C "$REPO_ROOT" -cf - services go.mod go.sum ml/artifacts \
  | in_guest tar -C "$GUEST_BUILD_DIR" -xf -

ok 'context staged'

for svc in batch-scorer fraud-scorer; do
  heading "Building ${svc}:${IMAGE_TAG}"
  in_guest sudo docker build \
    --build-arg "GO_VERSION=${GO_VERSION}" \
    -f "${GUEST_BUILD_DIR}/services/${svc}/Dockerfile" \
    -t "${svc}:${IMAGE_TAG}" \
    -t "${svc}:current" \
    "$GUEST_BUILD_DIR"
done

heading 'Result'
in_guest sudo docker images --format '  {{.Repository}}:{{.Tag}}  {{.Size}}' \
  | grep -E 'batch-scorer|fraud-scorer' | head -6

# The tag is written where deploy.sh can read it, so `make deploy` runs the
# image `make build` just produced rather than whatever was there before.
printf '%s\n' "$IMAGE_TAG" > "${REPO_ROOT}/.tmp-image-tag"
ok "image tag recorded: ${IMAGE_TAG}"

info ''
info '  Deploy it with: make deploy'
