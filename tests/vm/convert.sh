#!/usr/bin/env bash
#
# Convert a fresh guest twice, start the Podman quadlet and schedule a reboot; tests/vm/test.sh runs this.

set -Eeuo pipefail
shopt -s inherit_errexit

export LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive

readonly ADMIN='nosu'
readonly PASSWORD_FILE="/home/${ADMIN}/admin-password"

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo

convert() {
  ansible-playbook -i 'localhost,' -c local -e "{\"nosu_admin_users\": [\"${ADMIN}\"]}" \
    "${repo}/ansible/convert.yml"
}

main() {
  local second password

  apt-get update -qq
  apt-get install -qq --assume-yes ansible >/dev/null

  # The playbook must stop before changing anything while the administrator has no password.
  if convert; then
    printf 'conversion accepted an administrator without a password\n' >&2
    return 1
  fi

  # Throwaway guest password, kept for the checks after the reboot and never shown.
  password="$(head -c 24 /dev/urandom | base64)"
  install -m 0600 -o "${ADMIN}" -g "${ADMIN}" /dev/null "${PASSWORD_FILE}"
  printf '%s\n' "${password}" >"${PASSWORD_FILE}"
  printf '%s:%s\n' "${ADMIN}" "${password}" | chpasswd

  convert
  second="$(convert)"
  printf '%s\n' "${second}"
  if ! grep -Eq 'changed=0 .*failed=0' <<<"${second}"; then
    printf 'second run reported changes\n' >&2
    return 1
  fi

  ansible-playbook -i 'localhost,' -c local "${repo}/ansible/playbook.yml"

  # Delayed so this SSH session ends cleanly first.
  systemd-run --on-active=15 --timer-property=AccuracySec=1s systemctl reboot
}

main "$@" </dev/null
