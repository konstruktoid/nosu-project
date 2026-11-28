#!/usr/bin/env bash
#
# Fail when a setuid or setgid file exists under the given directories; apt runs this after dpkg.
#
# Usage: nosu-audit DIRECTORY...

set -Eeuo pipefail
shopt -s inherit_errexit

PATH='/usr/sbin:/usr/bin:/sbin:/bin'
export PATH
export LC_ALL=C

main() {
  local found

  if (($# == 0)); then
    printf 'usage: nosu-audit DIRECTORY...\n' >&2
    return 64
  fi

  found="$(find "$@" -xdev -type f -perm /6000 -printf '%m %u:%g %p\n')"
  if [[ -n ${found} ]]; then
    printf 'nosu-audit: setuid or setgid files found; rerun ansible/convert.yml:\n%s\n' "${found}" >&2
    return 1
  fi
}

main "$@"
