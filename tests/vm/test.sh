#!/usr/bin/env bash
#
# Convert a throwaway guest, reboot it and check the result. Exits non-zero on any failed check.
#
# Usage: tests/vm/test.sh

set -Eeuo pipefail
shopt -s inherit_errexit

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo

# Expanded by the guest shell; run0 is the only way to root once sudo is purged.
# shellcheck disable=SC2016
readonly CHECKS='python3 -I "$HOME/w/tests/vm/run0.py" "$HOME/admin-password" run0 bash "$HOME/w/tests/vm/assert.sh"'

main() {
  tar -C "${repo}" -c ansible tests/vm |
    VM_AFTER_REBOOT="${CHECKS}" "${repo}/tests/vm/run.sh" \
      'mkdir w && tar -x -C w && sudo bash w/tests/vm/convert.sh'
}

main "$@"
