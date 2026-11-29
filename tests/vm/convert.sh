#!/usr/bin/env bash
#
# Convert a fresh guest twice, start the Podman quadlet and schedule a reboot; tests/vm/test.sh runs this.

set -Eeuo pipefail
shopt -s inherit_errexit

export LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive

readonly ADMIN='nosu'
readonly PASSWORD_FILE="/home/${ADMIN}/admin-password"
readonly HOME_IMAGE='/var/lib/nosu-home.img'
readonly NESTED='/usr/local/lib/nosu-nested'

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo

convert() {
  ansible-playbook -i 'localhost,' -c local -e "{\"nosu_admin_users\": [\"${ADMIN}\"]}" \
    "${repo}/ansible/convert.yml"
}

# Moves /home to its own filesystem, which the conversion must keep mounted.
separate_home() {
  truncate --size=2G "${HOME_IMAGE}"
  mkfs.ext4 -q "${HOME_IMAGE}"
  mount -o loop "${HOME_IMAGE}" /mnt
  cp -a /home/. /mnt/
  umount /mnt
  printf '%s /home ext4 loop 0 2\n' "${HOME_IMAGE}" >>/etc/fstab
  mount /home
}

main() {
  local first second password

  apt-get update -qq
  apt-get install -qq --assume-yes ansible >/dev/null
  separate_home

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

  # A mount without an fstab entry must also stop the playbook.
  mount -t tmpfs tmpfs /var/tmp
  if first="$(convert)" || ! grep -qF '/var/tmp is mounted but has no fstab entry' <<<"${first}"; then
    printf 'conversion did not refuse a mount without an fstab entry:\n%s\n' "${first}" >&2
    return 1
  fi
  umount /var/tmp

  # A setuid file on a filesystem mounted below /usr.
  mkdir "${NESTED}"
  mount -t tmpfs tmpfs "${NESTED}"
  install -m 4755 /usr/bin/true "${NESTED}/setuid"

  convert
  if [[ -u ${NESTED}/setuid ]]; then
    printf 'conversion skipped a nested filesystem\n' >&2
    return 1
  fi
  second="$(convert)"
  printf '%s\n' "${second}"
  if ! grep -Eq 'changed=0 .*failed=0' <<<"${second}"; then
    printf 'second run reported changes\n' >&2
    return 1
  fi
  umount "${NESTED}"
  rmdir "${NESTED}"

  ansible-playbook -i 'localhost,' -c local "${repo}/ansible/playbook.yml"

  # Delayed so this SSH session ends cleanly first.
  systemd-run --on-active=15 --timer-property=AccuracySec=1s systemctl reboot
}

main "$@" </dev/null
