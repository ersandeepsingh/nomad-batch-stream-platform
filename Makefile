# Deterministic command interface for the Nomad batch + stream platform.
#
# Every target below is either implemented or explicitly reserved. Reserved
# targets exit non-zero via scripts/not-implemented.sh rather than returning 0
# and letting a later milestone look finished when it is not.
#
# PORTABILITY NOTE: macOS ships GNU Make 3.81, which predates .SHELLFLAGS
# (GNU Make 3.82) and silently ignores it. .SHELLFLAGS is declared below for
# Make 3.82+ and CI, but nothing here depends on it: every recipe line is a
# single command, and all real logic lives in scripts/*.sh, each of which sets
# its own `set -Eeuo pipefail`. Failure detection therefore comes from Make's
# own per-line exit-status check, which works on 3.81.

SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

# Deterministic output regardless of the developer's locale or timezone, so
# that sorting, date formatting and collation do not vary between machines.
export LC_ALL := C
export LANG := C
export TZ := UTC

# This repository has no compiled targets for Make to infer.
MAKEFLAGS += --no-builtin-rules
.SUFFIXES:

# Version pins live in exactly one place. Hyphen-prefixed so that a missing
# file yields a clear message from `make validate-layout` rather than an
# opaque Make parse error.
-include versions.env

VERSIONS_FILE := versions.env
SCRIPTS := scripts
INFRA_SCRIPTS := infra/scripts

# Directories that are generated locally and never tracked. `make clean`
# removes exactly these and nothing else.
GENERATED_DIRS := ./build ./dist ./.tmp ./.cache ./coverage ./.tmp-image-tag

# Paths excluded from `make tree`. Generated, vendored, or confidential.
TREE_PRUNE := -name .git -o -name .vagrant -o -name .venv -o -name data \
  -o -name build -o -name dist -o -name .tmp -o -name .cache \
  -o -name coverage -o -name .DS_Store

.PHONY: help versions doctor tree \
        validate validate-layout validate-pins validate-shell ci clean \
        up down destroy cluster-status vm-shell \
        build deploy platform-status stage-replay load-labels replay \
        data train test demo

# ---------------------------------------------------------------------------
# Implemented targets
# ---------------------------------------------------------------------------

help:
	@printf 'nomad-batch-stream-platform\n'
	@printf '\n'
	@printf 'Implemented targets\n'
	@printf '  %-16s %s\n' 'help'            'Show this list of targets (default goal).'
	@printf '  %-16s %s\n' 'versions'        'Print the pinned tool and runtime versions.'
	@printf '  %-16s %s\n' 'doctor'          'Diagnose local tooling; reports every missing tool at once.'
	@printf '  %-16s %s\n' 'tree'            'Print the repository tree, excluding generated paths.'
	@printf '  %-16s %s\n' 'validate'        'Run every offline check: layout, pins, shell syntax.'
	@printf '  %-16s %s\n' 'validate-layout' 'Assert the scaffold files and directories exist.'
	@printf '  %-16s %s\n' 'validate-pins'   'Assert version pins are exact, complete and non-floating.'
	@printf '  %-16s %s\n' 'validate-shell'  'Parse every shell script with bash -n.'
	@printf '  %-16s %s\n' 'ci'              'What CI runs. Currently an alias for validate.'
	@printf '  %-16s %s\n' 'clean'           'Remove generated build directories. Never touches data or models.'
	@printf '\n'
	@printf 'Cluster lifecycle\n'
	@printf '  %-16s %s\n' 'up'             'Bring up the Nomad cluster: 1 server + 3 clients in a Lima VM.'
	@printf '  %-16s %s\n' 'cluster-status' 'Assert the cluster shape. Exits non-zero if it is wrong.'
	@printf '  %-16s %s\n' 'vm-shell'       'Open a shell inside the cluster VM.'
	@printf '  %-16s %s\n' 'down'           'Stop the cluster. Durable data survives.'
	@printf '  %-16s %s\n' 'destroy'        'Delete the VM and all its state. Asks for confirmation.'
	@printf '\n'
	@printf 'Machine learning (offline; no Python ships)\n'
	@printf '  %-16s %s\n' 'data'  'Download datasets into ./data. Never committed.'
	@printf '  %-16s %s\n' 'train' 'Train models and export committed JSON artifacts.'
	@printf '  %-16s %s\n' 'test'  'Run the tests. Parity against scikit-learn is the important one.'
	@printf '\n'
	@printf 'Platform\n'
	@printf '  %-16s %s\n' 'build'           'Build the service images inside the cluster VM.'
	@printf '  %-16s %s\n' 'deploy'          'Deploy the platform: datastores, migrations, then services.'
	@printf '  %-16s %s\n' 'platform-status' 'Assert the platform works. Exits non-zero if it does not.'
	@printf '  %-16s %s\n' 'stage-replay'    'Copy the replay dataset onto the cluster host volume.'
	@printf '  %-16s %s\n' 'load-labels'     'Load held-out fraud labels into ground_truth.'
	@printf '  %-16s %s\n' 'replay'          'Dispatch the fraud producer and wait for the consumer to drain.'
	@printf '\n'
	@printf 'Reserved targets (not implemented; each exits non-zero)\n'
	@printf '  %-16s %s\n' 'demo'  'Run the documented end-to-end demonstration.'
	@printf '\n'
	@printf 'down, clean and destroy are distinct: down stops workloads, clean removes\n'
	@printf 'generated build output, destroy discards the environment and its state.\n'

versions:
	@test -f '$(VERSIONS_FILE)' || { printf 'ERROR %s is missing; version pins cannot be read.\n' '$(VERSIONS_FILE)' >&2; exit 1; }
	@printf '%-12s%s\n' 'Nomad:'      '$(NOMAD_VERSION)'
	@printf '%-12s%s\n' 'Traefik:'    '$(TRAEFIK_VERSION)'
	@printf '%-12s%s\n' 'PostgreSQL:' '$(POSTGRES_VERSION)'
	@printf '%-12s%s\n' 'Redis:'      '$(REDIS_VERSION)'
	@printf '%-12s%s\n' 'Go:'         '$(GO_VERSION)'
	@printf '%-12s%s\n' 'Python:'     '$(PYTHON_VERSION)'

doctor:
	@$(SCRIPTS)/doctor.sh

tree:
	@find . \( $(TREE_PRUNE) \) -prune -o -print | sort | sed 's|[^/]*/|  |g'

validate-layout:
	@$(SCRIPTS)/validate-layout.sh

validate-pins:
	@$(SCRIPTS)/validate-pins.sh

validate-shell:
	@$(SCRIPTS)/validate-shell.sh

validate: validate-layout validate-pins validate-shell
	@printf 'ok    all offline validations passed\n'

ci: validate

clean:
	@rm -rf $(GENERATED_DIRS)
	@printf 'ok    removed generated directories: %s\n' '$(GENERATED_DIRS)'
	@printf 'note  data/ and ml/artifacts/ are deliberately left untouched\n'

# ---------------------------------------------------------------------------
# Cluster lifecycle
#
# down, clean and destroy are deliberately distinct:
#   down    stops the cluster, durable data survives
#   clean   removes generated build output on the host
#   destroy deletes the VM and every byte of state in it
# ---------------------------------------------------------------------------

up:
	@$(INFRA_SCRIPTS)/cluster-up.sh

cluster-status:
	@$(INFRA_SCRIPTS)/cluster-status.sh

vm-shell:
	@limactl shell nomad-cluster

down:
	@$(INFRA_SCRIPTS)/cluster-down.sh

destroy:
	@$(INFRA_SCRIPTS)/cluster-destroy.sh

# ---------------------------------------------------------------------------
# Platform
# ---------------------------------------------------------------------------

deploy:
	@$(INFRA_SCRIPTS)/deploy.sh

platform-status:
	@$(INFRA_SCRIPTS)/platform-status.sh

stage-replay:
	@$(INFRA_SCRIPTS)/stage-replay-data.sh

load-labels:
	@$(INFRA_SCRIPTS)/load-ground-truth.sh

replay:
	@$(INFRA_SCRIPTS)/replay.sh $(ARGS)

# ---------------------------------------------------------------------------
# Reserved targets
#
# Each belongs to a later milestone and fails loudly with exit status 2. A
# placeholder that returned 0 would let `make deploy` or `make test` read as
# success in a transcript, which is worse than having no target at all.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Machine learning (offline only — no Python ever ships)
# ---------------------------------------------------------------------------

# Extra arguments for the data downloader, e.g.
#   make data ARGS="--only=agnews"
#   make data ARGS="--force"
ARGS ?=

data:
	@$(SCRIPTS)/fetch-data.sh $(ARGS)

train:
	@$(SCRIPTS)/train.sh

build:
	@$(INFRA_SCRIPTS)/build-images.sh

test:
	@$(SCRIPTS)/test.sh $(ARGS)

demo:
	@$(SCRIPTS)/not-implemented.sh demo
