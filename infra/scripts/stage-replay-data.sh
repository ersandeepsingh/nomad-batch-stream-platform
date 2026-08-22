#!/usr/bin/env bash
set -Eeuo pipefail

# Copies the replay dataset onto the cluster's `replaydata` host volume.
#
# Separate from `make deploy` on purpose. The file is hundreds of megabytes and
# changes only when `make data` re-downloads, so copying it on every deploy
# would add minutes to a command that otherwise takes seconds.
#
# It is also skipped when the guest already has a file of the same size, so
# re-running is cheap.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=infra/scripts/cluster-common.sh
. "${script_dir}/cluster-common.sh"

REPLAY_SRC="${REPO_ROOT}/data/card_replay.csv"
GUEST_VOLUME="/opt/nomad/volumes/replaydata"
GUEST_FILE="${GUEST_VOLUME}/card_replay.csv"

require_limactl
instance_exists || die 'cluster does not exist. Run: make up'
[ "$(instance_status)" = "Running" ] || die 'cluster is not running. Run: make up'

[ -f "$REPLAY_SRC" ] || die "data/card_replay.csv not found. Run \`make data\` first."

local_size=$(wc -c < "$REPLAY_SRC" | tr -d ' ')
guest_size=$(in_guest stat -c %s "$GUEST_FILE" 2>/dev/null || printf '0')

heading 'Replay dataset'
info "  local: $(du -h "$REPLAY_SRC" | cut -f1)"

if [ "$guest_size" = "$local_size" ]; then
  ok 'already staged on the cluster (same size); nothing to copy'
  exit 0
fi

info '  copying into the guest (this takes a moment)'

# Streamed through stdin rather than `limactl copy` so nothing lands in /tmp
# first — the guest disk is the scarce resource here.
in_guest sudo install -d -o root -g root -m 0755 "$GUEST_VOLUME"
in_guest sudo sh -c "cat > '${GUEST_FILE}.partial'" < "$REPLAY_SRC"
in_guest sudo chmod 0644 "${GUEST_FILE}.partial"

# Rename only after a complete copy, so an interrupted transfer never leaves a
# truncated CSV that the producer would happily replay half of.
in_guest sudo mv "${GUEST_FILE}.partial" "$GUEST_FILE"

staged=$(in_guest stat -c %s "$GUEST_FILE")
if [ "$staged" != "$local_size" ]; then
  die "copy incomplete: ${staged} bytes on the cluster, ${local_size} locally"
fi

rows=$(in_guest sh -c "wc -l < '$GUEST_FILE'" | tr -d ' ')
ok "staged ${rows} lines to ${GUEST_FILE}"
