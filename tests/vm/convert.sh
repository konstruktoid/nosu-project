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
readonly NOAUTO='/mnt/nosu-noauto'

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

# Runs the conversion, which must fail with the given message.
expect_refusal() {
  local output

  if output="$(convert)" || ! grep -qF "$1" <<<"${output}"; then
    printf 'conversion did not fail with "%s":\n%s\n' "$1" "${output}" >&2
    return 1
  fi
}

# Adds a mounted and an unmounted fstab entry, both without nosuid.
add_filesystems() {
  mkdir "${NOAUTO}"
  printf 'nosu-srv /srv tmpfs size=16m 0 0\n' >>/etc/fstab
  printf 'nosu-noauto %s tmpfs noauto,size=16m 0 0\n' "${NOAUTO}" >>/etc/fstab
  mount /srv
}

main() {
  local second password

  apt-get update -qq
  apt-get install -qq --assume-yes ansible >/dev/null
  separate_home
  add_filesystems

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

  # Mounts without an fstab entry must stop the playbook: any lacking nosuid, and any on /var/tmp.
  mount -t tmpfs tmpfs /media
  expect_refusal '/media is mounted but has no fstab entry'
  umount /media
  mount -t tmpfs -o nosuid tmpfs /var/tmp
  expect_refusal '/var/tmp is mounted but has no fstab entry'
  umount /var/tmp

  # The final verification must catch a live mount that differs from its fstab entry.
  mount -t tmpfs tmpfs /media
  printf 'nosu-media /media tmpfs nosuid 0 0\n' >>/etc/fstab
  expect_refusal 'Mounted without nosuid: /media'
  umount /media
  sed -i '/^nosu-media /d' /etc/fstab

  # A setuid file on a filesystem mounted below /usr.
  mkdir "${NESTED}"
  mount -t tmpfs -o nosuid tmpfs "${NESTED}"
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

  if ! grep -Eq "^nosu-noauto ${NOAUTO} tmpfs [^ ]*nosuid" /etc/fstab || findmnt --mountpoint "${NOAUTO}"; then
    printf 'the noauto entry was not edited, or was mounted\n' >&2
    return 1
  fi

  ansible-playbook -i 'localhost,' -c local "${repo}/ansible/playbook.yml"

  # Delayed so this SSH session ends cleanly first.
  systemd-run --on-active=15 --timer-property=AccuracySec=1s systemctl reboot
}

main "$@" </dev/null
