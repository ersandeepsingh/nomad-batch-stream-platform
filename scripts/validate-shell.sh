#!/usr/bin/env bash
set -Eeuo pipefail

# Parses every shell script in the repository with `bash -n`.
#
# `bash -n` catches syntax errors only; it does not execute anything, which is
# what makes it safe to run over scripts that provision infrastructure.
# ShellCheck would catch more and is worth adding later, but it is an external
# dependency and this milestone must validate on a machine that has nothing
# beyond bash, make and git installed.
#
# Discovery uses `git ls-files --cached --others --exclude-standard` rather
# than `--cached` alone. Checking only tracked files would silently pass on the
# very commit that introduces new scripts, since those files are not yet in the
# index — a check that succeeds by finding nothing is worse than no check.

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/common.sh
. "${script_dir}/common.sh"

cd "$REPO_ROOT"

list_shell_scripts() {
  if in_git_repo; then
    # Tracked plus untracked-but-not-ignored, so new scripts are covered
    # before they are ever staged.
    git ls-files --cached --others --exclude-standard -- '*.sh'
  else
    find . -type f -name '*.sh' \
      \( -path ./.git -o -path ./.venv -o -path ./data \) -prune -o \
      -type f -name '*.sh' -print
  fi
}

scripts=$(list_shell_scripts | sort -u)

if [ -z "$scripts" ]; then
  die "no shell scripts found; validate-shell would have passed vacuously"
fi

failures=0
checked=0

while IFS= read -r file; do
  [ -n "$file" ] || continue
  [ -f "$file" ] || continue
  checked=$((checked + 1))
  if bash -n "$file" 2>/dev/null; then
    ok "bash -n ${file}"
  else
    err "bash -n failed: ${file}"
    # Re-run without suppression so the caller sees the parser's message.
    bash -n "$file" || true
    failures=$((failures + 1))
  fi
done <<EOF
$scripts
EOF

if [ "$failures" -ne 0 ]; then
  err "validate-shell: ${failures} of ${checked} script(s) failed to parse"
  exit 1
fi

ok "validate-shell: ${checked} script(s) parsed cleanly"
