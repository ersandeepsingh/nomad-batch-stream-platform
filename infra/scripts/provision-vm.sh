#!/usr/bin/env bash
set -Eeuo pipefail

# Provisions the Nomad cluster INSIDE the Lima guest.
#
# This runs as a normal user with passwordless sudo, not as root. It is
# idempotent: running it again on a provisioned VM converges rather than
# duplicating work, which is what makes `make up` safe to re-run after a
# partial failure.
#
# Inputs, passed as environment variables by infra/scripts/cluster-up.sh:
#   NOMAD_VERSION  - exact version to install, from versions.env
#   STAGE_DIR      - directory in the guest holding the copied config files
#
# It does NOT deploy any workload. Bringing up the cluster and deploying jobs
# onto it are separate milestones with separate targets.

NOMAD_VERSION="${NOMAD_VERSION:?NOMAD_VERSION must be set}"
STAGE_DIR="${STAGE_DIR:-/tmp/nomad-cluster-stage}"

NOMAD_BIN=/usr/local/bin/nomad
NOMAD_CONFIG_DIR=/etc/nomad.d
NOMAD_DATA_DIR=/opt/nomad/data
NOMAD_VOLUME_DIR=/opt/nomad/volumes
CLIENTS="1 2 3"

log() { printf '[provision] %s\n' "$*"; }

# --- 1. base packages ------------------------------------------------------
#
# unzip is needed for the Nomad archive; the rest are for the verification
# commands the acceptance matrix calls for.

install_packages() {
  local wanted="unzip curl ca-certificates jq"
  local missing=""
  local pkg
  for pkg in $wanted; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      missing="${missing} ${pkg}"
    fi
  done

  if [ -z "$missing" ]; then
    log "base packages already present"
    return 0
  fi

  log "installing base packages:${missing}"
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
  # shellcheck disable=SC2086
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $missing
}

# --- 2. Docker -------------------------------------------------------------
#
# Ubuntu's docker.io package rather than Docker's own repository: one less
# external apt source, and the Nomad docker driver does not care which build
# of the daemon it talks to.

install_docker() {
  if command -v docker >/dev/null 2>&1; then
    log "docker already installed: $(docker --version)"
  else
    log "installing docker"
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io
  fi

  sudo systemctl enable --now docker
  log "docker service: $(systemctl is-active docker)"
}

# --- 3. Nomad binary -------------------------------------------------------
#
# Downloaded at a pinned version and verified against the checksum committed
# in infra/nomad/checksums.txt. An unverified binary is not installed, and a
# version with no committed checksum is a hard failure rather than a warning.

install_nomad() {
  local arch archive url staged_sums workdir

  if [ -x "$NOMAD_BIN" ] && "$NOMAD_BIN" version 2>/dev/null | grep -q "v${NOMAD_VERSION}"; then
    log "nomad ${NOMAD_VERSION} already installed"
    return 0
  fi

  case "$(uname -m)" in
    aarch64 | arm64) arch=arm64 ;;
    x86_64 | amd64) arch=amd64 ;;
    *) log "ERROR: unsupported guest architecture $(uname -m)"; exit 1 ;;
  esac

  archive="nomad_${NOMAD_VERSION}_linux_${arch}.zip"
  url="https://releases.hashicorp.com/nomad/${NOMAD_VERSION}/${archive}"
  staged_sums="${STAGE_DIR}/checksums.txt"

  if [ ! -f "$staged_sums" ]; then
    log "ERROR: ${staged_sums} was not staged; cannot verify the download"
    exit 1
  fi

  if ! grep -q "  ${archive}\$" "$staged_sums"; then
    log "ERROR: no checksum committed for ${archive}."
    log "       NOMAD_VERSION was bumped without updating infra/nomad/checksums.txt."
    exit 1
  fi

  workdir=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$workdir'" EXIT

  log "downloading ${archive}"
  curl -fsSL -o "${workdir}/${archive}" "$url"

  log "verifying checksum"
  grep "  ${archive}\$" "$staged_sums" > "${workdir}/expected.sha256"
  ( cd "$workdir" && sha256sum -c expected.sha256 )

  log "installing to ${NOMAD_BIN}"
  unzip -o -q "${workdir}/${archive}" nomad -d "$workdir"
  sudo install -o root -g root -m 0755 "${workdir}/nomad" "$NOMAD_BIN"

  rm -rf "$workdir"
  trap - EXIT

  log "installed: $("$NOMAD_BIN" version | head -n 1)"
}

# --- 4. directories --------------------------------------------------------
#
# Nomad refuses to start a client whose declared host_volume path does not
# already exist, so these must be created before the units are enabled.

create_directories() {
  local i

  sudo install -d -o root -g root -m 0755 "$NOMAD_CONFIG_DIR"
  sudo install -d -o root -g root -m 0755 "$NOMAD_DATA_DIR"
  sudo install -d -o root -g root -m 0755 "${NOMAD_DATA_DIR}/server"

  for i in $CLIENTS; do
    sudo install -d -o root -g root -m 0755 "${NOMAD_DATA_DIR}/client-${i}"
  done

  # Static host volumes, on client-1 only. These are the paths ADR-004 commits
  # to: durable state lives on the data node's filesystem and nowhere else.
  sudo install -d -o root -g root -m 0755 "$NOMAD_VOLUME_DIR"
  sudo install -d -o root -g root -m 0777 "${NOMAD_VOLUME_DIR}/pgdata"
  sudo install -d -o root -g root -m 0777 "${NOMAD_VOLUME_DIR}/redisdata"

  # Replay dataset for the fraud producer. World-readable rather than
  # world-writable: the producer mounts it read-only.
  sudo install -d -o root -g root -m 0755 "${NOMAD_VOLUME_DIR}/replaydata"

  log "directories ready"
}

# --- 5. configuration and units --------------------------------------------

install_configs() {
  local i

  sudo install -o root -g root -m 0644 "${STAGE_DIR}/server.hcl" "${NOMAD_CONFIG_DIR}/server.hcl"
  for i in $CLIENTS; do
    sudo install -o root -g root -m 0644 \
      "${STAGE_DIR}/client-${i}.hcl" "${NOMAD_CONFIG_DIR}/client-${i}.hcl"
  done

  sudo install -o root -g root -m 0644 \
    "${STAGE_DIR}/nomad-server.service" /etc/systemd/system/nomad-server.service
  sudo install -o root -g root -m 0644 \
    "${STAGE_DIR}/nomad-client@.service" /etc/systemd/system/nomad-client@.service

  sudo systemctl daemon-reload
  log "configuration installed"
}

# --- 6. start the agents ---------------------------------------------------
#
# The server must be accepting RPC before the clients try to register,
# otherwise the clients spend their first seconds logging connection errors.

validate_configs() {
  local i
  log "validating agent configuration"
  # `nomad config validate` parses the file and rejects unknown keys, which is
  # the check that catches an invented stanza field before systemd hides it in
  # a restart loop.
  sudo "$NOMAD_BIN" config validate "${NOMAD_CONFIG_DIR}/server.hcl"
  for i in $CLIENTS; do
    sudo "$NOMAD_BIN" config validate "${NOMAD_CONFIG_DIR}/client-${i}.hcl"
  done
}

start_agents() {
  local i deadline

  log "starting nomad-server"
  sudo systemctl enable --now nomad-server.service

  deadline=$(( $(date +%s) + 60 ))
  until curl -fsS http://127.0.0.1:4646/v1/status/leader >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "ERROR: server did not elect a leader within 60s"
      sudo journalctl -u nomad-server.service --no-pager -n 50 >&2
      exit 1
    fi
    sleep 1
  done
  log "server has a leader: $(curl -fsS http://127.0.0.1:4646/v1/status/leader)"

  for i in $CLIENTS; do
    if sudo systemctl is-active --quiet "nomad-client@${i}.service"; then
      # Already running: restart so a newly declared host volume (replaydata)
      # is fingerprinted. enable --now is a no-op on an active unit and would
      # leave the scheduler believing the volume does not exist.
      log "restarting nomad-client@${i} to apply config"
      sudo systemctl restart "nomad-client@${i}.service"
    else
      log "starting nomad-client@${i}"
      sudo systemctl enable --now "nomad-client@${i}.service"
    fi
  done
}

# --- 7. scheduler configuration --------------------------------------------
#
# Memory oversubscription is OFF by default, and with it off Nomad silently
# ignores every `memory_max` in every jobspec — `nomad job validate` warns, but
# a running job gives no indication. Tasks then get hard-capped at their
# reservation and are OOM-killed on a burst that the jobspec explicitly allowed
# for.
#
# It is enabled here because this cluster is memory-constrained: the compute
# nodes have ~1950 MB each, so reserving worst-case headroom permanently would
# waste most of it. Oversubscription lets a worker reserve 256 MB and burst to
# 384 MB, with the reservation being what the scheduler packs against.
#
# This is a runtime API setting rather than agent config, so it must be applied
# after the server has a leader — which is why it lives here and not in an .hcl.

configure_scheduler() {
  log "enabling memory oversubscription (otherwise memory_max is ignored)"

  local current
  current=$(sudo "$NOMAD_BIN" operator scheduler get-config -json 2>/dev/null \
    | grep -o '"MemoryOversubscriptionEnabled":[^,}]*' | cut -d: -f2 | tr -d ' ' || true)

  if [ "$current" = "true" ]; then
    log "memory oversubscription already enabled"
    return 0
  fi

  if sudo "$NOMAD_BIN" operator scheduler set-config -memory-oversubscription=true >/dev/null 2>&1; then
    log "memory oversubscription enabled"
  else
    log "WARNING: could not enable memory oversubscription; memory_max will be ignored"
  fi
}

main() {
  log "provisioning Nomad ${NOMAD_VERSION} cluster (1 server, 3 clients)"
  install_packages
  install_docker
  install_nomad
  create_directories
  install_configs
  validate_configs
  start_agents
  configure_scheduler
  log "provisioning complete"
}

main "$@"
