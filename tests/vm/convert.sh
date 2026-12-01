#!/usr/bin/env bash
#
# Convert a fresh guest twice, start the Podman quadlet and schedule a reboot; tests/vm/test.sh runs this.
#
# Usage: convert.sh default|separate-usr

set -Eeuo pipefail
shopt -s inherit_errexit

export LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive

readonly ADMIN='nosu'
readonly PASSWORD_FILE="/home/${ADMIN}/admin-password"
readonly HOME_IMAGE='/var/lib/nosu-home.img'
readonly VAR_TMP_IMAGE='/var/lib/nosu-var-tmp.img'
readonly COLLECTIONS='/var/lib/nosu-collections'
readonly NESTED='/usr/local/lib/nosu-nested'
readonly NOAUTO='/mnt/nosu-noauto'
readonly OPT_TARGET='/var/lib/nosu-opt'

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo

# The versions in requirements.yml, searched before the ones Ubuntu's ansible package ships.
install_collections() {
  local module doc

  export ANSIBLE_COLLECTIONS_PATH="${COLLECTIONS}"
  ansible-galaxy collection install -r "${repo}/ansible/requirements.yml" -p "${COLLECTIONS}"
  for module in ansible.posix.mount community.general.capabilities containers.podman.podman_secret; do
    doc="$(ansible-doc "${module}")"
    if ! grep -qF "${COLLECTIONS}/" <<<"${doc}"; then
      printf '%s is not loaded from the pinned collections\n' "${module}" >&2
      return 1
    fi
  done
}

convert() {
  ansible-playbook -i 'localhost,' -c local -e "{\"nosu_admin_users\": [\"${ADMIN}\"]}" \
    "$@" "${repo}/ansible/convert.yml"
}

# Moves a directory to its own filesystem, which the conversion must keep mounted.
# Arguments: directory, image file
separate_filesystem() {
  truncate --size=2G "$2"
  mkfs.ext4 -q "$2"
  mount -o loop "$2" /mnt
  cp -a "$1/." /mnt/
  umount /mnt
  printf '%s %s ext4 loop 0 2\n' "$2" "$1" >>/etc/fstab
  mount "$1"
}

# Runs the conversion, which must fail with the given message; further arguments go to ansible-playbook.
expect_refusal() {
  local message="$1" output
  shift

  if output="$(convert "$@")" || ! grep -qF "${message}" <<<"${output}"; then
    printf 'conversion did not fail with "%s":\n%s\n' "${message}" "${output}" >&2
    return 1
  fi
}

# Adds a mounted and an unmounted fstab entry, both without nosuid and with a trailing slash.
add_filesystems() {
  mkdir "${NOAUTO}"
  printf 'nosu-srv /srv/ tmpfs size=16m 0 0\n' >>/etc/fstab
  printf 'nosu-noauto %s/ tmpfs noauto,size=16m 0 0\n' "${NOAUTO}" >>/etc/fstab
  mount /srv
}

convert_twice() {
  local second

  convert
  second="$(convert)"
  printf '%s\n' "${second}"
  if ! grep -Eq 'changed=0 .*failed=0' <<<"${second}"; then
    printf 'second run reported changes\n' >&2
    return 1
  fi
}

# Converts a guest with separate filesystems, odd fstab entries and layouts the playbook must refuse.
convert_default_layout() {
  # Mounts without an fstab entry must stop the playbook: any lacking nosuid, and any on /var/tmp.
  mount -t tmpfs tmpfs /media
  expect_refusal '/media is mounted but has no fstab entry'
  umount /media
  mount -t tmpfs -o nosuid tmpfs /var/tmp
  expect_refusal '/var/tmp is mounted but has no fstab entry'
  umount /var/tmp

  # A bind mount of /var/tmp would hide this one.
  mkdir /var/tmp/nosu-below
  mount -t tmpfs -o nosuid tmpfs /var/tmp/nosu-below
  expect_refusal '/var/tmp/nosu-below is mounted below /var/tmp'
  umount /var/tmp/nosu-below
  rmdir /var/tmp/nosu-below

  separate_filesystem /var/tmp "${VAR_TMP_IMAGE}"

  printf '%s\n' 'nosu-space /mnt/nosu\040space tmpfs noauto 0 0' >>/etc/fstab
  expect_refusal 'has an escaped fstab field'
  sed -i '/^nosu-space /d' /etc/fstab

  expect_refusal 'nosu_setid_paths must be absolute paths' -e '{"nosu_setid_paths": ["/opt/a b"]}'

  # The final verification must catch a live mount that differs from its fstab entry.
  mount -t tmpfs tmpfs /media
  printf 'nosu-media /media tmpfs nosuid 0 0\n' >>/etc/fstab
  expect_refusal 'Mounted without nosuid: /media'
  umount /media
  sed -i '/^nosu-media /d' /etc/fstab

  # Stands in for a separate /usr, which must stay without nosuid for the file capabilities to work.
  printf '/usr /usr none bind 0 0\n' >>/etc/fstab
  mount --bind /usr /usr

  mount -o remount,bind,nosuid /usr
  expect_refusal '/usr has nosuid in /proc/self/mounts'
  mount -o remount,bind,suid /usr
  sed -i 's|^/usr /usr none bind |/usr /usr none bind,nosuid |' /etc/fstab
  expect_refusal '/usr has nosuid in /etc/fstab'
  sed -i 's|^/usr /usr none bind,nosuid |/usr /usr none bind |' /etc/fstab

  # A setuid file on a filesystem mounted below /usr.
  mkdir "${NESTED}"
  mount -t tmpfs -o nosuid tmpfs "${NESTED}"
  install -m 4755 /usr/bin/true "${NESTED}/setuid"

  # A setuid file below an audited path that is a symlink.
  mv /opt "${OPT_TARGET}"
  ln -s "${OPT_TARGET}" /opt
  install -m 4755 /usr/bin/true /opt/nosu-setuid

  convert_twice
  if [[ -u ${OPT_TARGET}/nosu-setuid ]]; then
    printf 'conversion skipped a symlinked path\n' >&2
    return 1
  fi
  if [[ -u ${NESTED}/setuid ]]; then
    printf 'conversion skipped a nested filesystem\n' >&2
    return 1
  fi
  umount "${NESTED}"
  rmdir "${NESTED}"
  dpkg-statoverride --remove /opt/nosu-setuid
  rm /opt/nosu-setuid /opt
  mv "${OPT_TARGET}" /opt

  if ! findmnt --noheadings --output OPTIONS --mountpoint /usr | awk '"," $0 "," ~ ",nosuid," { exit 1 }' ||
    ! grep -qx '/usr /usr none bind 0 0' /etc/fstab; then
    printf 'conversion added nosuid to /usr\n' >&2
    return 1
  fi
  # Removed before the reboot, as the initramfs would try to mount a /usr entry.
  sed -i '\|^/usr /usr |d' /etc/fstab
  umount --lazy /usr

  if (($(grep -c '^nosu-noauto ' /etc/fstab) != 1 || $(grep -c '^nosu-srv ' /etc/fstab) != 1)) ||
    ! grep -Eq "^nosu-noauto ${NOAUTO}/ tmpfs [^ ]*nosuid" /etc/fstab || findmnt --mountpoint "${NOAUTO}"; then
    printf 'a trailing-slash entry was duplicated or not edited, or the noauto one was mounted\n' >&2
    return 1
  fi
}

main() {
  local scenario="${1:?scenario}" password

  apt-get update -qq
  apt-get install -qq --assume-yes ansible git >/dev/null
  install_collections
  if [[ ${scenario} == 'default' ]]; then
    separate_filesystem /home "${HOME_IMAGE}"
    add_filesystems
  fi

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

  if [[ ${scenario} == 'default' ]]; then
    convert_default_layout
  else
    convert_twice
  fi

  ansible-playbook -i 'localhost,' -c local "${repo}/ansible/playbook.yml"

  # Delayed so this SSH session ends cleanly first.
  systemd-run --on-active=15 --timer-property=AccuracySec=1s systemctl reboot
}

main "$@" </dev/null
