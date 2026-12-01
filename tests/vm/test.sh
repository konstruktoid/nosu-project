#!/usr/bin/env bash
#
# Convert throwaway guests, reboot them and check the result. Exits non-zero on any failed check.
#
# Usage: tests/vm/test.sh [default|separate-usr]...

set -Eeuo pipefail
shopt -s inherit_errexit

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo

# Expanded by the guest shell; run0 is the only way to root once sudo is purged.
# shellcheck disable=SC2016
readonly CHECKS='python3 -I "$HOME/w/tests/vm/run0.py" "$HOME/admin-password" run0 bash "$HOME/w/tests/vm/assert.sh"'
readonly UNPACK='mkdir w && tar -x -C w'

# Argument: default or separate-usr
run_scenario() {
  local convert="sudo bash w/tests/vm/convert.sh $1"

  printf '== %s\n' "$1"
  case "$1" in
    default)
      # The trailing newline checks that run.sh does not wait for a reboot nobody scheduled.
      tar -C "${repo}" -c ansible tests/vm |
        VM_AFTER_REBOOT="${CHECKS} $1"$'\n' "${repo}/tests/vm/run.sh" "${UNPACK} && ${convert}"
      ;;
    separate-usr)
      tar -C "${repo}" -c ansible tests/vm |
        VM_EXTRA_DISK=8G VM_AFTER_REBOOT="${convert}"$'\n'"${CHECKS} $1" \
          "${repo}/tests/vm/run.sh" "${UNPACK} && sudo bash w/tests/vm/separate-usr.sh"
      ;;
    *)
      printf 'unknown scenario: %s\n' "$1" >&2
      return 64
      ;;
  esac
}

main() {
  local scenario

  if (($# == 0)); then
    set -- default separate-usr
  fi
  for scenario in "$@"; do
    run_scenario "${scenario}"
  done
}

main "$@"
