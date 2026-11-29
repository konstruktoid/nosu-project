#!/usr/bin/env bash
#
# Move /usr of a fresh guest to its own disk and schedule a reboot; tests/vm/test.sh runs this.

set -Eeuo pipefail
shopt -s inherit_errexit

export LC_ALL=C

readonly DEVICE='/dev/disk/by-id/virtio-nosuextra'
readonly LABEL='nosu-usr'

main() {
  mkfs.ext4 -q -L "${LABEL}" "${DEVICE}"
  mount "${DEVICE}" /mnt
  # Nothing may be installed between this copy and the reboot.
  cp -a /usr/. /mnt/
  umount /mnt
  printf 'LABEL=%s /usr ext4 defaults 0 2\n' "${LABEL}" >>/etc/fstab
  update-initramfs -u

  # Delayed so this SSH session ends cleanly first.
  systemd-run --on-active=15 --timer-property=AccuracySec=1s systemctl reboot
}

main "$@" </dev/null
